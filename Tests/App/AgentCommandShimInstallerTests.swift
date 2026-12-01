@testable import ToasttyApp
import CoreState
import Foundation
import XCTest

final class AgentCommandShimInstallerTests: XCTestCase {
    func testSyncInstallationUsesExplicitInstanceDirectory() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectoryURL) }
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let instanceDirectoryURL = homeDirectoryURL.appendingPathComponent("instance", isDirectory: true)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            installationDirectoryURL: instanceDirectoryURL,
            managedCommandNames: ["codex"],
            helperExecutablePathProvider: { helperURL.path }
        )

        let installation = try XCTUnwrap(installer.syncInstallation(enabled: true))

        XCTAssertEqual(installation.directoryURL, instanceDirectoryURL)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: instanceDirectoryURL.appendingPathComponent("codex").path
            ),
            helperURL.path
        )
        // Every installation also wraps `gh`, whatever agents it was given,
        // so that a finished task's agent cannot open another pull request.
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: instanceDirectoryURL.appendingPathComponent("gh").path
            ),
            helperURL.path
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: runtimePaths.agentShimDirectoryURL.appendingPathComponent("codex").path
            )
        )
    }

    func testSyncInstallationCreatesManagedLinksWhenEnabled() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            helperExecutablePathProvider: { helperURL.path }
        )

        let syncedInstallation = try installer.syncInstallation(enabled: true)
        let installation = try XCTUnwrap(syncedInstallation)

        XCTAssertEqual(installation.directoryURL.path, runtimePaths.agentShimDirectoryURL.path)
        for commandName in ["codex", "cdx", "claude", "pi"] {
            let linkURL = installation.directoryURL.appendingPathComponent(commandName, isDirectory: false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: linkURL.path))
            XCTAssertEqual(
                try FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path),
                helperURL.path
            )
        }
    }

    // An installed build puts ~/.toastty/bin first on a terminal's PATH, and
    // the shipped skills run `toastty` from there.
    func testSyncInstallationLinksToasttyToTheCLIUntilDisabled() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectoryURL) }
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let cliURL = try makeExecutableHelper(in: homeDirectoryURL, named: "bundled-toastty")
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            helperExecutablePathProvider: { helperURL.path },
            cliExecutablePathProvider: { cliURL.path }
        )

        let installation = try XCTUnwrap(installer.syncInstallation(enabled: true))
        let toasttyURL = installation.directoryURL.appendingPathComponent("toastty", isDirectory: false)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: toasttyURL.path), cliURL.path)

        _ = try installer.syncInstallation(enabled: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: toasttyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtimePaths.agentShimDirectoryURL.path))
    }

    // A runtime-isolated instance directory holds its own copy of the CLI,
    // and a user may have linked their own `toastty`.
    func testSyncInstallationLeavesAToasttyItDidNotCreate() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectoryURL) }
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let cliURL = try makeExecutableHelper(in: homeDirectoryURL, named: "bundled-toastty")
        let userCLIURL = try makeExecutableHelper(in: homeDirectoryURL, named: "users-toastty")
        let instanceDirectoryURL = homeDirectoryURL.appendingPathComponent("instance", isDirectory: true)
        let userDirectoryURL = homeDirectoryURL.appendingPathComponent("user-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: instanceDirectoryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDirectoryURL, withIntermediateDirectories: true)
        let stagedURL = try makeExecutableHelper(in: instanceDirectoryURL, named: "toastty")
        let userLinkURL = userDirectoryURL.appendingPathComponent("toastty", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: userLinkURL.path, withDestinationPath: userCLIURL.path)
        let installers = [instanceDirectoryURL, userDirectoryURL].map { directoryURL in
            AgentCommandShimInstaller(
                runtimePaths: ToasttyRuntimePaths.resolve(homeDirectoryPath: homeDirectoryURL.path, environment: [:]),
                installationDirectoryURL: directoryURL,
                managedCommandNames: ["claude"],
                helperExecutablePathProvider: { helperURL.path },
                cliExecutablePathProvider: { cliURL.path }
            )
        }

        for enabled in [true, false] {
            for installer in installers {
                _ = try installer.syncInstallation(enabled: enabled)
            }
            XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: stagedURL.path))
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: stagedURL.path))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: userLinkURL.path), userCLIURL.path)
        }
    }

    func testSyncInstallationCreatesConfiguredWrapperLinksWhenEnabled() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            managedCommandNames: ["codex", "claude", "pi", "run-sandboxed.sh", "agent-safehouse"],
            helperExecutablePathProvider: { helperURL.path }
        )

        let syncedInstallation = try installer.syncInstallation(enabled: true)
        let installation = try XCTUnwrap(syncedInstallation)

        for commandName in ["run-sandboxed.sh", "agent-safehouse"] {
            let linkURL = installation.directoryURL.appendingPathComponent(commandName, isDirectory: false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: linkURL.path))
            XCTAssertEqual(
                try FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path),
                helperURL.path
            )
        }
    }

    func testSyncInstallationRemovesStaleManagedWrapperLinksWhenConfiguredSetShrinks() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )

        let initialInstaller = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            managedCommandNames: ["codex", "claude", "pi", "run-sandboxed.sh"],
            helperExecutablePathProvider: { helperURL.path }
        )
        _ = try initialInstaller.syncInstallation(enabled: true)

        let updatedInstaller = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            managedCommandNames: ["codex", "claude", "pi"],
            helperExecutablePathProvider: { helperURL.path }
        )
        _ = try updatedInstaller.syncInstallation(enabled: true)

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: runtimePaths.agentShimDirectoryURL
                    .appendingPathComponent("run-sandboxed.sh", isDirectory: false)
                    .path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: runtimePaths.agentShimDirectoryURL
                    .appendingPathComponent("codex", isDirectory: false)
                    .path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: runtimePaths.agentShimDirectoryURL
                    .appendingPathComponent("claude", isDirectory: false)
                    .path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: runtimePaths.agentShimDirectoryURL
                    .appendingPathComponent("pi", isDirectory: false)
                    .path
            )
        )
    }

    func testSyncInstallationRemovesEmptyManagedShimDirectoryWhenDisabled() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            helperExecutablePathProvider: { helperURL.path }
        )

        _ = try installer.syncInstallation(enabled: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: runtimePaths.agentShimDirectoryURL.path))

        let disabledInstallation = try installer.syncInstallation(enabled: false)

        XCTAssertNil(disabledInstallation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtimePaths.agentShimDirectoryURL.path))
    }

    func testSyncInstallationKeepsUnrelatedFilesWhenDisablingManagedLinks() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            helperExecutablePathProvider: { helperURL.path }
        )

        let syncedInstallation = try installer.syncInstallation(enabled: true)
        let installation = try XCTUnwrap(syncedInstallation)
        let unrelatedFileURL = installation.directoryURL.appendingPathComponent("keep-me.txt", isDirectory: false)
        try "keep".write(to: unrelatedFileURL, atomically: true, encoding: .utf8)

        _ = try installer.syncInstallation(enabled: false)

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: installation.directoryURL.appendingPathComponent("codex", isDirectory: false).path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: installation.directoryURL.appendingPathComponent("claude", isDirectory: false).path
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFileURL.path))
    }

    func testSyncInstallationKeepsUnrelatedSymlinksWhenConfiguredSetShrinks() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        let initialInstaller = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            managedCommandNames: ["codex", "claude", "pi", "run-sandboxed.sh"],
            helperExecutablePathProvider: { helperURL.path }
        )
        let installation = try XCTUnwrap(initialInstaller.syncInstallation(enabled: true))
        let unrelatedTargetURL = homeDirectoryURL.appendingPathComponent("custom-target", isDirectory: false)
        try "custom".write(to: unrelatedTargetURL, atomically: true, encoding: .utf8)
        let unrelatedLinkURL = installation.directoryURL.appendingPathComponent("custom-wrapper", isDirectory: false)
        try FileManager.default.createSymbolicLink(
            atPath: unrelatedLinkURL.path,
            withDestinationPath: unrelatedTargetURL.path
        )

        let updatedInstaller = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            managedCommandNames: ["codex", "claude", "pi"],
            helperExecutablePathProvider: { helperURL.path }
        )
        _ = try updatedInstaller.syncInstallation(enabled: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedLinkURL.path))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: unrelatedLinkURL.path),
            unrelatedTargetURL.path
        )
    }

    func testInstallDoesNotOverwriteExistingNonSymlinkCommandFile() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let helperURL = try makeExecutableHelper(in: homeDirectoryURL)
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        try FileManager.default.createDirectory(at: runtimePaths.agentShimDirectoryURL, withIntermediateDirectories: true)
        let conflictingCommandURL = runtimePaths.agentShimDirectoryURL.appendingPathComponent("codex", isDirectory: false)
        try "custom wrapper".write(to: conflictingCommandURL, atomically: true, encoding: .utf8)
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            helperExecutablePathProvider: { helperURL.path }
        )

        XCTAssertThrowsError(try installer.syncInstallation(enabled: true)) { error in
            guard case .managedCommandConflict(let path) = error as? AgentCommandShimInstallerError else {
                return XCTFail("Expected managed command conflict, got \(error)")
            }
            XCTAssertEqual(path, conflictingCommandURL.path)
        }
        XCTAssertEqual(
            try String(contentsOf: conflictingCommandURL, encoding: .utf8),
            "custom wrapper"
        )
    }

    func testDisableLeavesUserSuppliedManagedCommandNamesUntouched() throws {
        let homeDirectoryURL = try makeTemporaryHomeDirectory()
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: homeDirectoryURL.path,
            environment: [:]
        )
        try FileManager.default.createDirectory(at: runtimePaths.agentShimDirectoryURL, withIntermediateDirectories: true)
        let codexURL = runtimePaths.agentShimDirectoryURL.appendingPathComponent("codex", isDirectory: false)
        let claudeURL = runtimePaths.agentShimDirectoryURL.appendingPathComponent("claude", isDirectory: false)
        let piURL = runtimePaths.agentShimDirectoryURL.appendingPathComponent("pi", isDirectory: false)
        try "custom codex".write(to: codexURL, atomically: true, encoding: .utf8)
        try "custom claude".write(to: claudeURL, atomically: true, encoding: .utf8)
        try "custom pi".write(to: piURL, atomically: true, encoding: .utf8)
        let installer = AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            helperExecutablePathProvider: { nil }
        )

        _ = try installer.syncInstallation(enabled: false)

        XCTAssertEqual(try String(contentsOf: codexURL, encoding: .utf8), "custom codex")
        XCTAssertEqual(try String(contentsOf: claudeURL, encoding: .utf8), "custom claude")
        XCTAssertEqual(try String(contentsOf: piURL, encoding: .utf8), "custom pi")
    }

    private func makeExecutableHelper(in directoryURL: URL, named name: String = "toastty-agent-shim-helper") throws -> URL {
        let helperURL = directoryURL.appendingPathComponent(name, isDirectory: false)
        FileManager.default.createFile(atPath: helperURL.path, contents: Data("#!/bin/sh\nexit 0\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: helperURL.path)
        return helperURL
    }
}

private func makeTemporaryHomeDirectory() throws -> URL {
    let directoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("toastty-agent-shim-installer-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    return directoryURL
}
