import CoreState
import Darwin
import Foundation
import Testing
@testable import ToasttyApp

/// `flock` locks of two open files conflict also within one process, so one
/// test process can stand in for both launches.
struct ToasttyStateDirectoryLockTests: AutomationSocketServerTestSupport {
    private let firstOwner = ToasttyStateDirectoryLock.Owner(processID: 111, bundlePath: "/Applications/Toastty.app")
    private let secondOwner = ToasttyStateDirectoryLock.Owner(processID: 222, bundlePath: "/tmp/Other/Toastty.app")

    @Test
    func secondClaimOnTheSameFolderIsRefusedUntilTheOwnerExits() throws {
        let rootURL = try makeShortTemporaryDirectory(prefix: "tsl")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let stateURL = rootURL.appending(path: "runtime-home", directoryHint: .isDirectory)

        let first = claim(stateURL, owner: firstOwner)
        guard case .acquired(let firstDescriptor) = first else {
            Issue.record("first claim was not acquired: \(first)")
            return
        }

        #expect(claim(stateURL, owner: secondOwner) == .heldByAnotherToastty(owner: firstOwner))

        // An alias of the folder opens the same lock file.
        let aliasURL = rootURL.appending(path: "alias", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: aliasURL, withDestinationURL: stateURL)
        #expect(claim(aliasURL, owner: secondOwner) == .heldByAnotherToastty(owner: firstOwner))

        // Process exit closes the descriptor; the next launch gets the
        // folder and records itself.
        close(firstDescriptor)
        let next = claim(stateURL, owner: secondOwner)
        guard case .acquired(let nextDescriptor) = next else {
            Issue.record("claim after the owner exited was not acquired: \(next)")
            return
        }
        defer { close(nextDescriptor) }
        #expect(claim(stateURL, owner: firstOwner) == .heldByAnotherToastty(owner: secondOwner))
    }

    @Test
    func separateFoldersAreClaimedSideBySide() throws {
        let rootURL = try makeShortTemporaryDirectory(prefix: "tsl")
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let first = claim(rootURL.appending(path: "one", directoryHint: .isDirectory), owner: firstOwner)
        let second = claim(rootURL.appending(path: "two", directoryHint: .isDirectory), owner: secondOwner)
        defer {
            for case .acquired(let descriptor) in [first, second] {
                close(descriptor)
            }
        }

        guard case .acquired = first, case .acquired = second else {
            Issue.record("separate folders were not both acquired: \(first), \(second)")
            return
        }
    }

    @Test
    func olderToasttyServingTheFolderSocketRefusesTheClaimAndKeepsNoLock() throws {
        let socketEnvironment = try makeRuntimeSocketEnvironment()
        defer { try? FileManager.default.removeItem(at: socketEnvironment.rootURL) }
        let runtimePaths = ToasttyRuntimePaths.resolve(environment: socketEnvironment.environment)
        let socketPath = try #require(runtimePaths.automationSocketFileURL?.path)

        // An older build binds the folder's socket and takes no lock.
        let listenerDescriptor = try bindAndListenRawSocket(socketPath: socketPath)
        let refused = claim(runtimePaths: runtimePaths, environment: socketEnvironment.environment)
        #expect(refused == .servedByOlderToastty(.init(processID: getpid(), evidencePath: socketPath)))

        // Once the older build quits, its socket file is stale and the
        // refused attempt above left no lock behind.
        close(listenerDescriptor)
        let admitted = claim(runtimePaths: runtimePaths, environment: socketEnvironment.environment)
        guard case .acquired(let descriptor) = admitted else {
            Issue.record("claim after the older build quit was not acquired: \(admitted)")
            return
        }
        close(descriptor)
    }

    @Test
    func ownSocketsSkipDeadProcessesAndOtherFiles() throws {
        let socketEnvironment = try makeRuntimeSocketEnvironment()
        defer { try? FileManager.default.removeItem(at: socketEnvironment.rootURL) }
        let livePerProcessName = "events-v1-\(getpid()).sock"
        let names = ["events-v1.sock", livePerProcessName, "events-v1-2147483646.sock", "events-v1-x1.sock", "current-socket.json"]

        // A runtime home: the stable socket and live per-process sockets.
        let runtimePaths = ToasttyRuntimePaths.resolve(environment: socketEnvironment.environment)
        let runtimeSocketDirectoryURL = try #require(runtimePaths.automationSocketFileURL?.deletingLastPathComponent())
        try createFiles(names, in: runtimeSocketDirectoryURL)
        let runtimeSockets = ToasttyStateDirectoryLock.ownSockets(
            runtimePaths: runtimePaths,
            environment: socketEnvironment.environment
        )
        #expect(runtimeSockets.map { URL(filePath: $0.path).lastPathComponent }.sorted() == ["events-v1.sock", livePerProcessName].sorted())
        #expect(runtimeSockets.first { $0.path.hasSuffix(livePerProcessName) }?.processID == getpid())

        // The shared user state: only per-process sockets, since a default
        // launch never binds `events-v1.sock`.
        var userEnvironment = socketEnvironment.environment
        userEnvironment.removeValue(forKey: ToasttyRuntimePaths.environmentKey)
        let userPaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: socketEnvironment.rootURL.path,
            environment: userEnvironment
        )
        try createFiles(names, in: AutomationSocketLocator.socketDirectoryURL(environment: userEnvironment))
        let userSockets = ToasttyStateDirectoryLock.ownSockets(runtimePaths: userPaths, environment: userEnvironment)
        #expect(userSockets.map { URL(filePath: $0.path).lastPathComponent } == [livePerProcessName])
    }

    @Test
    func perProcessSocketServedByAnotherProcessIsNotAnOlderOwner() throws {
        let rootURL = try makeShortTemporaryDirectory(prefix: "tsl")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        // This test process listens on a socket named after process 1, as an
        // app does that took the path from an inherited TOASTTY_SOCKET_PATH.
        let socketPath = rootURL.appending(path: "events-v1-1.sock").path
        let listenerDescriptor = try bindAndListenRawSocket(socketPath: socketPath)
        defer { close(listenerDescriptor) }

        #expect(ToasttyStateDirectoryLock.listeningOlderOwner(among: [.init(path: socketPath, processID: 1)]) == nil)
        #expect(
            ToasttyStateDirectoryLock.listeningOlderOwner(among: [.init(path: socketPath, processID: getpid())])
                == .init(processID: getpid(), evidencePath: socketPath)
        )
    }

    @Test
    func olderBuildRecordedInInstanceFileRefusesWhateverSocketItTook() throws {
        let rootURL = try makeShortTemporaryDirectory(prefix: "tsl")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let runtimeHomeURL = rootURL.appending(path: "runtime-home", directoryHint: .isDirectory)
        let environment = [
            ToasttyRuntimePaths.environmentKey: runtimeHomeURL.path,
            "TMPDIR": rootURL.appending(path: "tmp").path + "/",
        ]
        let runtimePaths = ToasttyRuntimePaths.resolve(environment: environment)
        let instanceFileURL = try #require(runtimePaths.instanceFileURL)
        try FileManager.default.createDirectory(at: runtimeHomeURL, withIntermediateDirectories: true)
        // A process that is not the claiming one stands in for an older
        // build with no socket in the folder.
        let olderProcess = Process()
        olderProcess.executableURL = URL(filePath: "/bin/sleep")
        olderProcess.arguments = ["30"]
        try olderProcess.run()
        defer { olderProcess.terminate() }
        let olderProcessID = olderProcess.processIdentifier

        try writeInstanceRecord(processID: olderProcessID, launchedAt: Date(), to: instanceFileURL)
        #expect(
            ToasttyStateDirectoryLock.olderOwner(runtimePaths: runtimePaths, environment: environment)
                == .init(processID: olderProcessID, evidencePath: instanceFileURL.path)
        )

        // A record from before that process started names a process that has
        // quit; its process ID now belongs to another process.
        try writeInstanceRecord(processID: olderProcessID, launchedAt: Date(timeIntervalSince1970: 1_000_000), to: instanceFileURL)
        #expect(ToasttyStateDirectoryLock.olderOwner(runtimePaths: runtimePaths, environment: environment) == nil)
    }

    @Test @MainActor
    func noticeBringsForwardOnlyTheRecordedApp() {
        let claim = ToasttyStateDirectoryLock.Claim.heldByAnotherToastty(owner: firstOwner)

        let recorded = ToasttyStateDirectoryInUseNotice.content(
            claim: claim,
            stateDirectoryPath: "/state",
            runningBundlePath: { _ in firstOwner.bundlePath }
        )
        #expect(recorded?.runningProcessID == firstOwner.processID)
        #expect(recorded?.details.contains(firstOwner.bundlePath) == true)

        // The recorded process ID now runs another app.
        let reused = ToasttyStateDirectoryInUseNotice.content(
            claim: claim,
            stateDirectoryPath: "/state",
            runningBundlePath: { _ in "/Applications/Safari.app" }
        )
        #expect(reused?.runningProcessID == nil)
        #expect(reused?.message.contains("/state") == true)
    }

    private func writeInstanceRecord(processID: Int32, launchedAt: Date, to url: URL) throws {
        let record: [String: Any] = [
            "pid": processID,
            "launchedAt": ISO8601DateFormatter().string(from: launchedAt),
            "socketPath": "/elsewhere/events-v1.sock",
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: url)
    }

    private func createFiles(_ names: [String], in directoryURL: URL) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        for name in names {
            FileManager.default.createFile(atPath: directoryURL.appending(path: name).path, contents: nil)
        }
    }

    private func claim(_ stateURL: URL, owner: ToasttyStateDirectoryLock.Owner) -> ToasttyStateDirectoryLock.Claim {
        ToasttyStateDirectoryLock.claim(stateDirectoryURL: stateURL, owner: owner, findOlderOwner: { nil })
    }

    private func claim(
        runtimePaths: ToasttyRuntimePaths,
        environment: [String: String]
    ) -> ToasttyStateDirectoryLock.Claim {
        ToasttyStateDirectoryLock.claim(
            stateDirectoryURL: runtimePaths.configDirectoryURL,
            owner: firstOwner,
            findOlderOwner: {
                ToasttyStateDirectoryLock.olderOwner(runtimePaths: runtimePaths, environment: environment)
            }
        )
    }
}
