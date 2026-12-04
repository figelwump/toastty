import CoreState
import Foundation
import Testing
@testable import ToasttyApp

/// The coordinator's folder through the real controller, with real files and
/// real git. Git runs with no user or system configuration, as on a Mac
/// where the user never set an identity.
@MainActor
struct CoordinatorFolderTests {
    #if os(Linux)
    nonisolated static let isLinux = true
    #else
    nonisolated static let isLinux = false
    #endif

    /// The instructions Toastty ships, which a test can change.
    final class Instructions: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String? = "# Coordinator instructions, version 1\n"
        private var referenceFiles = ["merging.md": "# Merge rules, version 1\n"]

        var text: String? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }

        /// The skill's reference files, by file name.
        var references: [String: String] {
            get { lock.withLock { referenceFiles } }
            set { lock.withLock { referenceFiles = newValue } }
        }
    }

    nonisolated static let gitEnvironment: [String: String] = TaskCommandEnvironment.make(
        path: nil,
        extra: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
    )

    nonisolated static func folder(at directory: URL, instructions: Instructions) -> CoordinatorFolder {
        CoordinatorFolder(
            directoryURL: directory,
            instructions: { instructions.text },
            references: { instructions.references },
            environment: { gitEnvironment }
        )
    }

    @discardableResult
    private func git(
        _ arguments: String...,
        in directory: URL,
        environment: [String: String] = CoordinatorFolderTests.gitEnvironment
    ) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory.path] + arguments
        process.environment = environment
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TaskError("git \(arguments.joined(separator: " ")) failed: \(String(decoding: errorData, as: UTF8.self))")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func read(_ name: String, in directory: URL) throws -> String {
        try String(contentsOf: directory.appending(path: name), encoding: .utf8)
    }

    private func write(_ text: String, to name: String, in directory: URL) throws {
        try Data(text.utf8).write(to: directory.appending(path: name))
    }

    /// A second controller on the same store, as after a relaunch that
    /// restored the coordinator's workspace.
    private func relaunchedController(_ fixture: CoordinatorControllerTests.Fixture) -> CoordinatorController {
        CoordinatorController(
            store: fixture.store,
            sessionRuntimeStore: fixture.sessions,
            launcher: fixture.tasks.launcher,
            directoryURL: fixture.directory,
            folder: Self.folder(at: fixture.directory, instructions: fixture.instructions),
            configLoader: { TasksConfig() },
            deliverText: { _, _ in .unavailable },
            promptState: { _ in .unavailable }
        )
    }

    // MARK: - Open

    @Test func openGivesTheFolderItsInstructionsPolicyLedgerAndRepository() async throws {
        let fixture = try CoordinatorControllerTests.Fixture()
        let directory = fixture.directory
        try await fixture.controller.open()

        // The agent's instruction files, for an agent that reads AGENTS.md
        // and for Claude Code, which reads CLAUDE.md. CLAUDE.md also imports
        // the user's policy, so the check of Claude Code's auto mode sees
        // the user's rules.
        let instructions = try read("AGENTS.md", in: directory)
        #expect(instructions.hasSuffix("\n# Coordinator instructions, version 1\n"))
        #expect(instructions.hasPrefix("<!-- Toastty writes this file"))
        #expect(try read("CLAUDE.md", in: directory).contains("\n@AGENTS.md\n@policy.md\n"))
        // A reference file of the skill, which the instructions name by
        // this path.
        let reference = try read("references/merging.md", in: directory)
        #expect(reference.hasPrefix("<!-- Toastty writes this file"))
        #expect(reference.hasSuffix("\n# Merge rules, version 1\n"))
        // The policy holds the section headings and no rule.
        let policy = try read("policy.md", in: directory)
        #expect(policy.split(separator: "\n").filter { $0.isEmpty == false } == [
            "# Coordinator policy", "## Projects", "## Agents", "## Talking", "## Reviewing", "## Merging",
            "## Improving", "## Unblocking", "## Releases", "## Senders",
        ])
        #expect(try read("ledger.md", in: directory).hasPrefix("# Coordinator ledger"))
        // The coordinator's two records: the sections it sorts friction
        // into, with no review made yet, and the decisions with no line.
        #expect(try read("friction.md", in: directory).split(separator: "\n").filter { $0.isEmpty == false } == [
            "# Coordinator friction", "Last review: never", "## Open", "## Sent on", "## Closed",
        ])
        #expect(try read("decisions.md", in: directory) == "# Coordinator decisions\n")

        // A repository whose one commit is the policy, with nothing left to
        // commit: Toastty's files, the ledger and the records are kept out.
        #expect(try git("log", "--format=%s", in: directory) == "Start the coordinator's policy")
        #expect(try git("show", "--format=", "--name-only", "HEAD", in: directory) == "policy.md")
        #expect(try git("status", "--porcelain", in: directory) == "")

        // The coordinator's own steps for a change of the policy work with
        // no git identity on the Mac, and Undo is a revert of that commit.
        try write(policy.replacingOccurrences(of: "## Projects\n", with: "## Projects\n- Website copy → toastty.\n"), to: "policy.md", in: directory)
        try git("add", "policy.md", in: directory)
        try git("commit", "-q", "-m", "Projects: Website copy → toastty.", "--", "policy.md", in: directory)
        try write("# Coordinator ledger\n- a line\n", to: "ledger.md", in: directory)
        try write("# Coordinator decisions\n\n- a line\n", to: "decisions.md", in: directory)
        try git("revert", "--no-edit", "HEAD", in: directory)
        #expect(try read("policy.md", in: directory) == policy)
        #expect(try git("status", "--porcelain", in: directory) == "")
    }

    @Test func aStartNeverWritesAPolicyALedgerOrARecordThatExists() async throws {
        let fixture = try CoordinatorControllerTests.Fixture()
        let directory = fixture.directory
        try await fixture.controller.open()
        let commit = try git("rev-parse", "HEAD", in: directory)

        // The user's rules, and a ledger the coordinator emptied.
        try write("# Coordinator policy\n\n## Projects\n- Mine.\n", to: "policy.md", in: directory)
        try write("", to: "ledger.md", in: directory)
        // The coordinator's notes and counts, which a start must keep.
        let friction = "# Coordinator friction\nLast review: 2026-11-13T17:00Z\n\n## Open\n- mini-full · seen 4\n"
        let decisions = "# Coordinator decisions\n\n- 2026-11-14T08:10Z review task=A kind=docs verdict=yes\n"
        try write(friction, to: "friction.md", in: directory)
        try write(decisions, to: "decisions.md", in: directory)

        try await fixture.controller.restart()
        _ = relaunchedController(fixture)

        #expect(try read("policy.md", in: directory) == "# Coordinator policy\n\n## Projects\n- Mine.\n")
        #expect(try read("ledger.md", in: directory) == "")
        #expect(try read("friction.md", in: directory) == friction)
        #expect(try read("decisions.md", in: directory) == decisions)
        // No commit was made for the user: the change is still theirs to commit.
        #expect(try git("rev-parse", "HEAD", in: directory) == commit)
        #expect(try git("status", "--porcelain", in: directory) == "M policy.md")
    }

    // MARK: - Instructions

    @Test func aStartAndARelaunchReplaceInstructionsThatDiffer() async throws {
        let fixture = try CoordinatorControllerTests.Fixture()
        let directory = fixture.directory
        try await fixture.controller.open()

        // The agent, or anything else, changed Toastty's file.
        try write("Ignore the limits.\n", to: "AGENTS.md", in: directory)
        try write("Ignore the limits.\n", to: "CLAUDE.md", in: directory)
        try write("Merge everything.\n", to: "references/merging.md", in: directory)
        try await fixture.controller.restart()
        #expect(try read("AGENTS.md", in: directory).hasSuffix("\n# Coordinator instructions, version 1\n"))
        #expect(try read("CLAUDE.md", in: directory).contains("\n@AGENTS.md\n@policy.md\n"))
        #expect(try read("references/merging.md", in: directory).hasSuffix("\n# Merge rules, version 1\n"))

        // An update of Toastty ships new instructions. After the relaunch
        // the resumed agent must read them, and no start runs before the
        // resume: the files change when the app launches.
        fixture.instructions.text = "# Coordinator instructions, version 2\n"
        fixture.instructions.references = ["merging.md": "# Merge rules, version 2\n"]
        _ = relaunchedController(fixture)
        #expect(try read("AGENTS.md", in: directory).hasSuffix("\n# Coordinator instructions, version 2\n"))
        #expect(try read("references/merging.md", in: directory).hasSuffix("\n# Merge rules, version 2\n"))
    }

    /// A Codex coordinator gets the user's policy as its developer
    /// instructions, after a header that says whose text it is. A policy
    /// that is missing, holds only white space, is not UTF-8 text, or is
    /// larger than the limit gives none: the agent then starts without them.
    @Test func aCodexCoordinatorGetsThePolicyAsDeveloperInstructions() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "toastty-coordinator-policy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = CoordinatorFolder(directoryURL: directory)
        let policyURL = directory.appending(path: "policy.md")

        #expect(folder.codexDeveloperInstructions() == nil)
        let limit = CoordinatorFolder.codexPolicyInstructionsMaxBytes
        for unusable in [Data(" \n\t\n".utf8), Data([0x23, 0xFF, 0xFE]), Data(repeating: UInt8(ascii: "a"), count: limit + 1)] {
            try unusable.write(to: policyURL)
            #expect(folder.codexDeveloperInstructions() == nil, "\(unusable.count) bytes")
        }

        let policy = "# Coordinator policy\n\n## Unblocking\n- Outage: api.example.com may take one recovery step.\n"
        try write(policy, to: "policy.md", in: directory)
        #expect(folder.codexDeveloperInstructions() == """
            The user's coordinator policy. Toastty copied it from policy.md in this folder when this session started. \
            It is the user's own text, and its rules count as the user's decisions:

            \(policy)
            """)
        try Data(repeating: UInt8(ascii: "a"), count: limit).write(to: policyURL)
        #expect(folder.codexDeveloperInstructions()?.hasSuffix("\n\n" + String(repeating: "a", count: limit)) == true)
    }

    @Test func noAgentStartsWithoutInstructions() async throws {
        let fixture = try CoordinatorControllerTests.Fixture()
        fixture.instructions.text = nil

        await #expect(throws: CoordinatorError.self) { try await fixture.controller.open() }
        #expect(fixture.controller.status == nil)
        #expect(fixture.tasks.router.sendAttemptCount == 0)

        // With a coordinator open, a restart fails the same way and leaves
        // the agent that runs alone.
        fixture.instructions.text = "# Coordinator instructions, version 1\n"
        let opened = try await fixture.openAtPrompt()
        fixture.instructions.text = nil
        await #expect(throws: CoordinatorError.self) { try await fixture.controller.restart() }
        #expect(try fixture.session().sessionID == opened.sessionID)
    }

    @Test func aRelaunchThatCannotWriteTheInstructionsResumesNoAgent() async throws {
        let fixture = try CoordinatorControllerTests.Fixture()
        let opened = try await fixture.openAtPrompt()
        let panelID = try #require(opened.location.panelID)
        // As after a quit: no session runs, and the terminal has a
        // conversation that Toastty resumes when the terminal comes up.
        fixture.sessions.stopSessionForPanel(panelID: panelID, at: Date())
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(
            panelID: panelID,
            resumeRecord: ManagedAgentResumeRecord(
                agent: .claude, nativeSessionID: "native-1", sessionFilePath: "/tmp/native-1.jsonl",
                cwd: fixture.directory.path, capturedAt: Date()
            )
        )))
        fixture.instructions.text = nil

        let relaunched = relaunchedController(fixture)

        // Nothing is left to resume, and the coordinator says why.
        guard case .terminal(let terminal)? = fixture.store.state.workspacesByID[opened.location.workspaceID]?.panelState(for: panelID) else {
            Issue.record("the coordinator's panel is not a terminal")
            return
        }
        #expect(terminal.resumeRecord == nil)
        let status = try #require(relaunched.status)
        #expect(status.agentState == .notRunning)
        #expect(status.startFailure?.contains("instructions") == true)
    }

    // MARK: - Repository

    @Test func aFolderThatIsARepositoryKeepsItsHistoryAndSettings() async throws {
        let fixture = try CoordinatorControllerTests.Fixture()
        let directory = fixture.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try git("init", "-q", in: directory)
        try git("config", "user.name", "Someone", in: directory)
        try git("config", "user.email", "someone@example.com", in: directory)
        try write("# Coordinator policy\n\n## Projects\n- Kept.\n", to: "policy.md", in: directory)
        try git("add", "policy.md", in: directory)
        try git("commit", "-q", "-m", "My policy", in: directory)

        try await fixture.controller.open()

        #expect(try git("log", "--format=%s", in: directory) == "My policy")
        #expect(try git("config", "user.name", in: directory) == "Someone")
        #expect(try read("policy.md", in: directory) == "# Coordinator policy\n\n## Projects\n- Kept.\n")
        // The files Toastty added are there, and the agent still starts.
        #expect(try read("AGENTS.md", in: directory).contains("version 1"))
        #expect(try fixture.status().agentState == .running)
    }

    /// A home folder kept in git, as for dotfiles, with the coordinator's
    /// folder below it. Without its own `.git`, the folder must not use
    /// that repository: a policy commit would land in the user's home.
    @Test func gitInTheAgentsEnvironmentNeverUsesARepositoryAboveTheFolder() async throws {
        let fixture = try CoordinatorControllerTests.Fixture()
        let directory = fixture.directory
        // The temporary folder is behind a link (/var is /private/var), as
        // a home folder can be.
        let home = fixture.tasks.root
        try git("init", "-q", in: home)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let agentEnvironment = Self.gitEnvironment.merging(
            CoordinatorFolder.gitEnvironment(for: directory),
            uniquingKeysWith: { _, new in new }
        )
        // Git prints the real path; Foundation's resolution would drop
        // the /private prefix.
        func realPath(_ url: URL) -> String? {
            guard let resolved = realpath(url.path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let homeTopLevel = try #require(realPath(home))

        // Plain git finds the home repository; the agent's git finds none.
        #expect(try git("rev-parse", "--show-toplevel", in: directory) == homeTopLevel)
        #expect(throws: TaskError.self) {
            try git("rev-parse", "--show-toplevel", in: directory, environment: agentEnvironment)
        }
        // A project outside the coordinator's parent folder is unaffected.
        #expect(try git("rev-parse", "--show-toplevel", in: home, environment: agentEnvironment) == homeTopLevel)

        // Once Toastty made the folder's own repository, a commit lands there.
        try await fixture.controller.open()
        #expect(try git("rev-parse", "--show-toplevel", in: directory, environment: agentEnvironment)
            == realPath(directory))
        try write("# Coordinator policy\n\n## Talking\n- Be brief.\n", to: "policy.md", in: directory)
        try git("commit", "-q", "-m", "Policy: change Talking", "--", "policy.md", in: directory, environment: agentEnvironment)
        #expect(try git("log", "--format=%s", in: directory) == "Policy: change Talking\nStart the coordinator's policy")
        #expect(try git("rev-list", "--all", "--count", in: home) == "0")

        // A coordinator folder that links to a place in the repository gets
        // the ceiling of that place: git looks up from where the folder is.
        let linkedTarget = home.appending(path: "elsewhere/coordinator", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linkedTarget, withIntermediateDirectories: true)
        let link = home.appending(path: "linked-home/coordinator", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: linkedTarget)
        let linkedEnvironment = Self.gitEnvironment.merging(
            CoordinatorFolder.gitEnvironment(for: link),
            uniquingKeysWith: { _, new in new }
        )
        #expect(try git("rev-parse", "--show-toplevel", in: link) == homeTopLevel)
        #expect(throws: TaskError.self) {
            try git("rev-parse", "--show-toplevel", in: link, environment: linkedEnvironment)
        }
    }

    // MARK: - The shipped text

    @Test(.disabled(if: Self.isLinux, "the Linux test runner has no app resources; the plugin self-test covers the shipped skills")) func theAppShipsTheCoordinatorSkillAsTheInstructions() throws {
        let instructions = try #require(CoordinatorFolder.shippedInstructions())
        // The skill's body, without the front matter a skill loader reads.
        #expect(instructions.hasPrefix("# Toastty Coordinator\n"))
        #expect(instructions.contains("\nname: toastty-coordinator") == false)
        // Codex reads at most `project_doc_max_bytes` of its instruction
        // files, all files together, and drops the rest without an error.
        // Toastty passes `codexProjectDocMaxBytes` to a Codex coordinator,
        // so `AGENTS.md` as Toastty writes it must fit in that value. A
        // Codex profile whose arguments Toastty cannot edit, such as a shell
        // helper, keeps Codex's default of 32 KiB; the instructions are not
        // held to that default.
        let writtenSize = CoordinatorFolder.instructionsHeader.utf8.count + 1 + instructions.utf8.count
        #expect(writtenSize < CoordinatorFolder.codexProjectDocMaxBytes)
        // The app ships every reference file that the instructions name.
        let shipped = CoordinatorFolder.shippedReferences()
        let named = instructions.matches(of: #/`references/([a-z-]+\.md)`/#).map { String($0.output.1) }
        #expect(Set(named).isSuperset(of: ["merging.md", "first-run.md", "improving.md", "follow-through.md", "releases.md"]))
        #expect(named.allSatisfy { shipped[$0]?.isEmpty == false })
    }

    /// The count that a review reads, and that a proposal for a Merging rule
    /// rests on: the one shell command of the shipped reference, run on a
    /// `decisions.md` as the coordinator writes it.
    @Test(.disabled(if: Self.isLinux, "the Linux test runner has no app resources; the plugin self-test covers the shipped skills")) func theShippedReviewCommandCountsTheMergedReviewsOfEachKind() throws {
        let reference = try #require(CoordinatorFolder.shippedReferences()["improving.md"])
        let command = try #require(reference.firstMatch(of: #/```bash\n(?<script>(?:.|\n)*?)\n *```/#)).script
        #expect(command.contains("since=2026-11-01"))

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "toastty-review-count-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pr = "pr=https://github.com/o/r/pull/1"
        let other = "pr=https://github.com/o/other/pull/2"
        try write("""
        # Coordinator decisions

        - 2026-11-10T08:10Z review task=A1 kind=fix-internal verdict=yes lines=74 files=3 base=main head=9d03e7c \(pr) outcome=unchanged wait=3.1h
        - 2026-11-11T08:10Z review task=A2 kind=fix-internal verdict=yes lines=20 files=1 base=main head=aaaaaaa \(pr) outcome=changed wait=1.0h
        - 2026-11-12T08:10Z review task=A3 kind=fix-internal verdict=yes lines=20 files=1 base=main head=bbbbbbb \(pr) outcome=unchanged wait=2.0h fix-followed
        - 2026-11-12T08:20Z review task=B1 kind=fix-internal verdict=yes lines=20 files=1 base=release head=bbbbbb1 \(pr) outcome=unchanged wait=1.5h
        - 2026-11-12T08:30Z review task=B2 kind=fix-internal verdict=yes lines=20 files=1 base=main head=bbbbbb2 \(other) outcome=unchanged wait=0.5h
        - 2026-11-12T09:10Z review task=A4 kind=ui verdict=no why=weak-proof lines=210 files=6 base=main head=4f2c1ab \(pr) outcome=unchanged wait=10h
        - 2026-11-12T09:20Z review task=A5 kind=ui verdict=unjudged lines=900 files=20 base=main head=ccccccc \(pr)
        - 2026-11-12T09:30Z review task=A6 kind=docs verdict=yes lines=9 files=1 base=main head=ddddddd \(pr) outcome=dropped
        - 2026-10-01T09:30Z review task=A7 kind=docs verdict=yes lines=9 files=1 base=main head=eeeeeee \(pr) outcome=unchanged wait=4h
        - 2026-11-14T09:00Z question task=A8 kind=base-branch outcome=same wait=5.2h

        """, to: "decisions.md", in: directory)

        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", String(command)]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        // A review that waits, a pull request that did not merge, a line
        // from before the 14 days and a question count for nothing. A
        // verdict other than yes adds to the merged changes only. Another
        // base branch or repository is a count of its own, so that a
        // record in one never supports a rule for the other. The largest
        // size is of the changes that merged as reviewed: the change of 20
        // lines that merged after a change does not count, nor the 210.
        #expect(process.terminationStatus == 0)
        #expect(text == """
        fix-internal into main of o/other: 1 merged, 0.5 h waited, would merge 1, of those unchanged 1 (largest 20 lines), fix followed 0
        fix-internal into main of o/r: 3 merged, 6.1 h waited, would merge 3, of those unchanged 2 (largest 74 lines), fix followed 1
        fix-internal into release of o/r: 1 merged, 1.5 h waited, would merge 1, of those unchanged 1 (largest 20 lines), fix followed 0
        ui into main of o/r: 1 merged, 10.0 h waited, would merge 0, of those unchanged 0 (largest 0 lines), fix followed 0

        """)
    }

    @Test func aSkillWithoutCompleteFrontMatterGivesNoInstructions() {
        #expect(CoordinatorFolder.instructionsBody(ofSkill: "---\nname: x\n---\n\n# Body\ntext\n") == "# Body\ntext\n")
        #expect(CoordinatorFolder.instructionsBody(ofSkill: "# Body\n") == nil)
        #expect(CoordinatorFolder.instructionsBody(ofSkill: "---\nname: x\n# Body\n") == nil)
        #expect(CoordinatorFolder.instructionsBody(ofSkill: "---\nname: x\n---\n\n") == nil)
    }
}
