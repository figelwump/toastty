import RemoteProtocol
import Darwin
import CoreState
import Foundation
import Testing
@testable import ToasttyApp

struct AutomationSocketServerTransportTests: AutomationSocketServerTestSupport {
    @Test
    func secondServerCannotStealALiveSocketPath() async {
        let socketPath = temporarySocketPath()
        let firstServer: (
            server: AutomationSocketServer,
            store: AppStore,
            panelID: UUID,
            workspaceID: UUID,
            sessionRuntimeStore: SessionRuntimeStore
        )
        do {
            firstServer = try await MainActor.run {
                try makeServer(socketPath: socketPath)
            }
        } catch {
            Issue.record("failed to start first server: \(error)")
            return
        }
        defer {
            withExtendedLifetime(firstServer.server) {}
        }

        do {
            try waitForSocket(at: socketPath)
        } catch {
            Issue.record("first server never became reachable: \(error)")
            return
        }

        do {
            _ = try await MainActor.run {
                _ = try makeServer(socketPath: socketPath)
            }
            Issue.record("second server unexpectedly started on an occupied socket path")
        } catch let startupError as AutomationSocketStartupError {
            #expect(startupError == .liveSocketPathInUse(socketPath))
        } catch {
            Issue.record("second server failed with unexpected error: \(error)")
        }

        do {
            let response = try sendEvent(
                AutomationEventEnvelope(
                    eventType: "session.start",
                    sessionID: "sess-still-live",
                    panelID: firstServer.panelID.uuidString,
                    requestID: UUID().uuidString,
                    payload: [
                        "agent": .string(AgentKind.codex.rawValue),
                    ]
                ),
                socketPath: socketPath
            )
            #expect(response.ok)
        } catch {
            Issue.record("first server stopped responding after second startup attempt: \(error)")
        }
    }

    #if os(Linux)
    @Test
    func recommendedSocketPathFallsBackWhenRuntimePreferredPathIsLive() throws {
        let runtimeSocketEnvironment = try makeRuntimeSocketEnvironment()
        defer {
            try? FileManager.default.removeItem(at: runtimeSocketEnvironment.rootURL)
        }
        let environment = runtimeSocketEnvironment.environment
        let runtimePaths = ToasttyRuntimePaths.resolve(environment: environment)
        let preferredSocketPath = try #require(runtimePaths.automationSocketFileURL?.path)
        let liveSocketFD = try bindAndListenRawSocket(socketPath: preferredSocketPath)
        defer {
            close(liveSocketFD)
            try? FileManager.default.removeItem(atPath: preferredSocketPath)
        }

        let resolvedSocketPath = AutomationSocketServer.recommendedSocketPath(
            preferredSocketPath: preferredSocketPath,
            environment: environment,
            processID: 4242
        )

        #expect(resolvedSocketPath != preferredSocketPath)
        #expect(resolvedSocketPath.hasSuffix("/events-v1-4242.sock"))
    }
    #endif

    @Test
    func staleSocketFileCanBeReplacedDuringStartup() async throws {
        let socketPath = temporarySocketPath()
        let staleSocketFD = try bindAndListenRawSocket(socketPath: socketPath)
        close(staleSocketFD)

        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        let response = try sendEvent(
            AutomationEventEnvelope(
                eventType: "session.start",
                sessionID: "sess-stale-replaced",
                panelID: server.panelID.uuidString,
                requestID: UUID().uuidString,
                payload: [
                    "agent": .string(AgentKind.codex.rawValue),
                ]
            ),
            socketPath: socketPath
        )
        #expect(response.ok)
    }

    @Test
    func fatalAcceptErrorsRestartTheListenerOnTheSameSocketPath() async throws {
        let socketPath = temporarySocketPath()
        let probe = ListenerRecoveryProbe()
        let acceptOverride = OneShotAcceptOverride(errorNumber: EBADF)
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                recoveryPolicy: AutomationSocketServerRecoveryPolicy(retryDelays: [0]),
                testHooks: AutomationSocketServerTestHooks(
                    acceptOverride: { _ in acceptOverride.nextResult() },
                    listenerDidStart: { _, recoveryAttempt in
                        probe.recordListenerStart(recoveryAttempt: recoveryAttempt)
                    },
                    recoveryDidSchedule: { attempt, errorNumber, delay in
                        probe.recordRecoverySchedule(attempt: attempt, errorNumber: errorNumber, delay: delay)
                    }
                )
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        // The server listens before makeServer returns. This connection must be
        // the first one: it meets the injected accept error, and the listener
        // closes. Another connection first (such as waitForSocket's) would meet
        // the error, and this one would be refused.
        try connectAndClose(socketPath: socketPath)
        try waitUntil("listener recovery was scheduled") {
            probe.recoverySchedulesSnapshot().count == 1
        }
        try waitUntil("listener restarted after fatal accept error") {
            probe.listenerStartsSnapshot().count >= 2
        }

        let response = try sendEvent(
            AutomationEventEnvelope(
                eventType: "session.start",
                sessionID: "sess-recovery",
                panelID: server.panelID.uuidString,
                requestID: UUID().uuidString,
                payload: [
                    "agent": .string(AgentKind.codex.rawValue),
                ]
            ),
            socketPath: socketPath
        )
        #expect(response.ok)
        let recoverySchedules = probe.recoverySchedulesSnapshot()
        let listenerStarts = probe.listenerStartsSnapshot()
        #expect(recoverySchedules.map { $0.attempt } == [1])
        #expect(recoverySchedules.map { $0.errorNumber } == [EBADF])
        #expect(listenerStarts == [nil, 1])
    }

    @Test
    func transientAcceptErrorsDoNotRestartTheListener() async throws {
        let socketPath = temporarySocketPath()
        let probe = ListenerRecoveryProbe()
        let acceptOverride = OneShotAcceptOverride(errorNumber: EINTR)
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                recoveryPolicy: AutomationSocketServerRecoveryPolicy(retryDelays: [0]),
                testHooks: AutomationSocketServerTestHooks(
                    acceptOverride: { _ in acceptOverride.nextResult() },
                    listenerDidStart: { _, recoveryAttempt in
                        probe.recordListenerStart(recoveryAttempt: recoveryAttempt)
                    },
                    recoveryDidSchedule: { attempt, errorNumber, delay in
                        probe.recordRecoverySchedule(attempt: attempt, errorNumber: errorNumber, delay: delay)
                    }
                )
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        // The server listens before makeServer returns; this first connection
        // meets the injected accept error.
        try connectAndClose(socketPath: socketPath)
        try await Task.sleep(for: .milliseconds(100))

        let response = try sendEvent(
            AutomationEventEnvelope(
                eventType: "session.start",
                sessionID: "sess-transient",
                panelID: server.panelID.uuidString,
                requestID: UUID().uuidString,
                payload: [
                    "agent": .string(AgentKind.codex.rawValue),
                ]
            ),
            socketPath: socketPath
        )
        #expect(response.ok)
        #expect(probe.recoverySchedulesSnapshot().isEmpty)
        #expect(probe.listenerStartsSnapshot() == [nil])
    }

    /// A request over the read buffer's cap is dropped without a response, so the
    /// caller sees a closed socket rather than the command's own result. The cap
    /// used to sit below the payloads app-control actions accept, which made a
    /// Scratchpad document larger than ~256 KiB fail that way instead of being
    /// stored or refused on its own terms.
    @Test
    func aRequestLargerThanTheOldBufferCapStillGetsAResponse() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "automation.command_that_does_not_exist",
                payload: [
                    "value": .string(String(repeating: "a", count: 512 * 1024)),
                ]
            ),
            socketPath: socketPath
        )

        // Reaching command dispatch at all is the point: a dropped request throws
        // in `send` instead, and a truncated one fails to parse as JSON.
        #expect(response.ok == false)
        #expect(response.error?.code == "UNKNOWN_COMMAND")
    }
}
