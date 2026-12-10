import CoreState
import Foundation
import Testing
@testable import ToasttyApp

struct AntigravityLaunchInstrumentationTests {
    @Test
    func stagesSkillsAndSettingsForOneLaunchAndPreservesPromptAndResume() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Toastty agy's fixture \(UUID())")
        defer { try? files.removeItem(at: root) }
        func skills(_ directory: String, _ skill: String) throws -> URL {
            let skills = root.appendingPathComponent(directory)
            let package = skills.appendingPathComponent(skill)
            try files.createDirectory(at: package, withIntermediateDirectories: true)
            try Data(skill.utf8).write(to: package.appendingPathComponent("SKILL.md"))
            return skills
        }
        let shipped = try skills("shipped", "toastty-task-start")
        let user = try skills("user", "my-task-skill")
        let store = ManagedAgentLaunchArtifactStore(rootDirectoryURL: root.appendingPathComponent("launches"))
        let nativeID = UUID().uuidString.lowercased()
        let prompt = "- task 'quoted'\nsecond line"
        // The task folder, named through a link as a shell's PWD can name it.
        let taskFolder = root.appendingPathComponent("task worktree")
        let linkedTaskFolder = root.appendingPathComponent("linked task")
        try files.createDirectory(at: taskFolder, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: linkedTaskFolder, withDestinationURL: taskFolder)
        let plan = try AntigravityLaunchInstrumentation.prepare(
            argv: ["agy", "--conversation", nativeID, "--model", "gemini-4-neon-xhigh", "--prompt-interactive", prompt],
            cliExecutablePath: "/usr/bin/true", sessionID: UUID().uuidString,
            workingDirectory: linkedTaskFolder.path + "/", fileManager: files,
            artifactStore: store,
            skillsIntegration: ClaudeSkillsLaunchConfiguration(
                pluginRootPath: root.path, skillsRootPath: shipped.path, version: "1", contentDigest: "test"
            ),
            userSkillsRootPath: user.path
        )
        let directory = try #require(plan.artifacts?.directoryURL)
        let overlay = directory.appendingPathComponent("customizations")
        let settingsURL = directory.appendingPathComponent("settings.json")
        #expect(Array(plan.argv.dropFirst(2)) == [
            "agy", "--settings", settingsURL.path, "--add-dir", overlay.path,
            "--conversation", nativeID, "--model", "gemini-4-neon-xhigh", "--prompt-interactive=\(prompt)",
        ])
        let settings = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        #expect(settings["useG1Credits"] as? Bool == false)
        #expect(settings["modelProvider"] as? String == "")
        // agy matches trusted folders by exact path, so both names of the
        // task folder are trusted for this launch.
        let taskFolderWithoutLinks = try #require(realpath(taskFolder.path, nil))
        defer { free(taskFolderWithoutLinks) }
        #expect(settings["trustedWorkspaces"] as? [String] == [
            linkedTaskFolder.path, String(cString: taskFolderWithoutLinks),
        ])
        let plugins = overlay.appendingPathComponent(".agents/plugins")
        let shippedPlugin = plugins.appendingPathComponent("toastty-managed")
        let copiedSkills = shippedPlugin.appendingPathComponent("skills")
        #expect(plan.environment[ToasttyLaunchContextEnvironment.skillsRootKey] == copiedSkills.path)
        #expect(try String(contentsOf: copiedSkills.appendingPathComponent("toastty-task-start/SKILL.md"), encoding: .utf8) == "toastty-task-start")
        #expect(try String(
            contentsOf: plugins.appendingPathComponent("toastty-managed-user/skills/my-task-skill/SKILL.md"), encoding: .utf8
        ) == "my-task-skill")
        #expect(files.isExecutableFile(atPath: shippedPlugin.appendingPathComponent("scripts/toastty-hook").path))
        #expect(!files.fileExists(atPath: root.appendingPathComponent(".agents").path))
    }

    @Test
    func rejectsProviderFlagsThatCanSelectAnotherConversationOrAccount() {
        for argv in [
            ["agy", "--continue"], ["agy", "--settings", "{}"], ["agy", "--remote-agent"],
            ["agy", "--conversation", "last"], ["env", "agy"],
            ["agy", "--model", "gemini-4-hydrogen"], ["agy", "--model", "gemini-4-neon-max"],
        ] {
            #expect(AntigravityLaunchInstrumentation.launchArguments(argv) == nil)
        }
    }

    @Test(arguments: [false, true])
    func invocationHookHoldsThePromptUntilTheExpectedSubscriptionAndConversation(resuming: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Toastty agy gate \(UUID())")
        defer { try? files.removeItem(at: root) }
        let nativeID = UUID().uuidString.lowercased()
        let sessionID = UUID().uuidString
        let plan = try AntigravityLaunchInstrumentation.prepare(
            argv: resuming ? ["agy", "--conversation", nativeID] : ["agy"], cliExecutablePath: "/usr/bin/true",
            sessionID: sessionID, workingDirectory: nil, fileManager: files,
            artifactStore: ManagedAgentLaunchArtifactStore(rootDirectoryURL: root),
            skillsIntegration: nil, userSkillsRootPath: nil
        )
        let launch = try #require(plan.artifacts?.directoryURL)
        let hook = launch.appendingPathComponent("customizations/.agents/plugins/toastty-managed/scripts/toastty-hook")
        func check(conversation: String, model: String = "gemini-4-neon-high", event: String = "PreInvocation") throws -> String? {
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            process.executableURL = hook
            process.arguments = [event]
            process.environment = [ToasttyLaunchContextEnvironment.sessionIDKey: sessionID]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: [
                "conversationId": conversation, "modelName": model,
            ]))
            try input.fileHandleForWriting.close()
            let response = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return (try JSONSerialization.jsonObject(with: response) as? [String: Any])?["terminationBehavior"] as? String
        }
        let subscription = launch.appendingPathComponent("subscription")
        try Data().write(to: subscription)
        if !resuming {
            #expect(try check(conversation: nativeID) == "terminate")
            #expect(try check(conversation: nativeID, event: "SessionStart") == nil)
            #expect(try check(conversation: UUID().uuidString, event: "SessionStart") == nil)
        }
        #expect(try check(conversation: "") == "terminate")
        #expect(try check(conversation: UUID().uuidString) == "terminate")
        #expect(try check(conversation: nativeID, model: "gemini-4-hydrogen") == "terminate")
        #expect(try check(conversation: nativeID) == nil)
        try files.removeItem(at: subscription)
        #expect(try check(conversation: nativeID) == "terminate")
    }
}
