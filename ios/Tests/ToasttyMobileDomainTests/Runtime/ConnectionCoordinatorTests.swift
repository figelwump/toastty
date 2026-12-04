import Foundation
import RemoteProtocol
import XCTest
@testable import ToasttyMobileDomain

final class ConnectionCoordinatorTests: XCTestCase {
    func testRESTSeedAndSocketOpenStillRequireFreshStreamSnapshot() async throws {
        let operations = OperationLog()
        let seed = snapshot(runID: runID(1), title: "REST seed")
        let fresh = snapshot(runID: runID(1), title: "Fresh stream")
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(seed)]
        )
        let subscription = ScriptedSubscription()
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(subscription)]
        )
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }

        let operationValues = await operations.values()
        XCTAssertEqual(operationValues, ["hello", "sessions", "connect"])
        var connectionState = await coordinator.currentState()
        XCTAssertEqual(connectionState.phase, .awaitingFreshSessionSnapshot)
        let sessions = await coordinator.sessionProjection()
        var sessionsState = await sessions.currentState()
        XCTAssertEqual(sessionsState.phase, .awaitingFreshSnapshot)
        XCTAssertEqual(sessionsState.snapshot, seed)

        await subscription.send(.sessionList(fresh))
        connectionState = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        sessionsState = await sessions.currentState()
        XCTAssertEqual(connectionState.consecutiveFailureCount, 0)
        XCTAssertEqual(sessionsState.phase, .live)
        XCTAssertEqual(sessionsState.snapshot, fresh)

        await coordinator.suspend()
    }

    func testFirstSnapshotDeadlineRejectsLateSnapshotAndReconnects() async throws {
        let operations = OperationLog()
        let deadlineSleeper = ControlledSleeper()
        let retrySleeper = ControlledSleeper()
        let closeGate = CancellationAwareGate()
        let seed = snapshot(runID: runID(1), title: "Seed")
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(seed)]
        )
        let subscription = ScriptedSubscription(closeGate: closeGate)
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(operations: operations, connections: [.success(subscription)]),
            sleeper: retrySleeper,
            firstSnapshotSleeper: deadlineSleeper,
            firstSnapshotTimeout: .seconds(15)
        )

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        try await withTimeout { try await deadlineSleeper.waitForRequestCount(1) }
        let durations = await deadlineSleeper.requestedDurations()
        XCTAssertEqual(durations, [.seconds(15)])
        await deadlineSleeper.advance()
        try await withTimeout { try await subscription.waitForCloseCount(1) }

        // The timeout has fired, but transport teardown has not yet completed.
        await subscription.send(.sessionList(snapshot(runID: runID(1), title: "Too late")))
        try await withTimeout { try await subscription.waitForCloseCount(2) }
        let sessions = await coordinator.sessionProjection()
        let projected = await sessions.currentState()
        XCTAssertEqual(projected.snapshot, seed)
        XCTAssertNotEqual(projected.phase, .live)

        await closeGate.open()
        try await withTimeout { try await retrySleeper.waitForRequestCount(1) }
        let state = await coordinator.currentState()
        XCTAssertEqual(state.phase, .reconnecting(failureCount: 1, showsBanner: false))
        XCTAssertEqual(state.latestTransportFailure, .timedOut)
        await coordinator.suspend()
    }

    func testFreshSnapshotCancelsDeadlineWithoutTimingOutQuietLiveStream() async throws {
        let operations = OperationLog()
        let deadlineSleeper = ControlledSleeper()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: runID(1), title: "Seed"))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(operations: operations, connections: [.success(subscription)]),
            firstSnapshotSleeper: deadlineSleeper
        )
        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        try await withTimeout { try await deadlineSleeper.waitForRequestCount(1) }
        let deadlineTask = await coordinator.firstSnapshotDeadlineTaskForTesting()
        XCTAssertNotNil(deadlineTask)

        await subscription.send(.sessionList(snapshot(runID: runID(1), title: "Fresh")))
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        await deadlineTask?.value
        await deadlineSleeper.advance()
        let state = await coordinator.currentState()
        let isClosed = await subscription.isClosed()
        let durations = await deadlineSleeper.requestedDurations()
        XCTAssertEqual(state.phase, .live)
        XCTAssertFalse(isClosed)
        XCTAssertEqual(durations.count, 1)
        await coordinator.suspend()
    }

    func testRetryBackoffAccumulatesUntilLiveAndShowsBannerAfterTwoFailures() async throws {
        let operations = OperationLog()
        let sleeper = ControlledSleeper()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [
                .failure(.network(reason: .offline)),
                .failure(.server(statusCode: 503, code: nil, message: nil)),
                .success(RemoteGatewayHelloResponse()),
            ],
            sessions: [.success(snapshot(runID: runID(1), title: "Seed"))]
        )
        let subscription = ScriptedSubscription()
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(subscription)]
        )
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: stream,
            sleeper: sleeper,
            jitter: FixedJitter(value: 0.5)
        )

        await coordinator.connectIfNeeded()
        try await withTimeout { try await sleeper.waitForRequestCount(1) }
        var state = await coordinator.currentState()
        XCTAssertEqual(state.phase, .reconnecting(failureCount: 1, showsBanner: false))
        XCTAssertEqual(state.latestTransportFailure, .offline)
        await sleeper.advance()

        try await withTimeout { try await sleeper.waitForRequestCount(2) }
        state = await coordinator.currentState()
        XCTAssertEqual(state.phase, .reconnecting(failureCount: 2, showsBanner: true))
        XCTAssertNil(state.latestTransportFailure)
        await sleeper.advance()

        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        let retryDurations = await sleeper.requestedDurations()
        XCTAssertEqual(retryDurations, [.seconds(1), .seconds(2)])
        await subscription.send(.sessionList(snapshot(runID: runID(1), title: "Fresh")))
        state = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        XCTAssertEqual(state.connectionGeneration, 3)
        XCTAssertEqual(state.consecutiveFailureCount, 0)
        XCTAssertNil(state.latestTransportFailure)

        await coordinator.suspend()
    }

    func testAdmissionAndAuthorizationFailuresNeverSceneRetry() async throws {
        let cases: [(GatewayFailure, ConnectionCoordinatorPhase)] = [
            (.unauthenticated(code: .unauthorized, message: nil), .requiresAuthentication),
            (.unauthenticated(code: .credentialInvalid, message: nil), .requiresAuthentication),
            (.unauthenticated(code: nil, message: nil), .requiresAuthentication),
            (.authorizationDenied(code: .originDenied, message: nil), .authorizationDenied),
            (.protocolMismatch(version: "2.0"), .incompatibleProtocol(version: "2.0")),
        ]

        for (failure, expectedPhase) in cases {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.failure(failure)]
            )
            let stream = ScriptedEventStream(operations: operations, connections: [])
            let sleeper = ControlledSleeper()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: stream,
                sleeper: sleeper,
                jitter: FixedJitter(value: 0.5)
            )

            await coordinator.connectIfNeeded()
            _ = try await coordinatorState(matching: { $0.phase == expectedPhase }, coordinator)
            var helloCallCount = await gateway.helloCallCount()
            var requestedDurations = await sleeper.requestedDurations()
            XCTAssertEqual(helloCallCount, 1)
            XCTAssertEqual(requestedDurations, [])

            await coordinator.resume(lifecycleSequence: 1)
            await coordinator.connectIfNeeded()
            helloCallCount = await gateway.helloCallCount()
            requestedDurations = await sleeper.requestedDurations()
            let finalState = await coordinator.currentState()
            XCTAssertEqual(helloCallCount, 1)
            XCTAssertEqual(requestedDurations, [])
            XCTAssertEqual(finalState.phase, expectedPhase)
        }
    }

    func testConversationCatchUpAuthFailureWinsOverSocketCloseError() async throws {
        let operations = OperationLog()
        let failure = GatewayFailure.unauthenticated(code: .unauthorized, message: nil)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: runID(1), title: "Seed"))],
            events: [ScriptedCall(result: .failure(failure))]
        )
        let subscription = ScriptedSubscription(closeFailure: .network(reason: .connectionLost))
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(subscription)]
        )
        let sleeper = ControlledSleeper()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: stream,
            sleeper: sleeper
        )
        _ = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        _ = try await coordinatorState(matching: { $0.phase == .requiresAuthentication }, coordinator)

        let retryDurations = await sleeper.requestedDurations()
        let subscriptionClosed = await subscription.isClosed()
        XCTAssertEqual(retryDurations, [])
        XCTAssertTrue(subscriptionClosed)
        await coordinator.resume(lifecycleSequence: 1)
        let helloCallCount = await gateway.helloCallCount()
        XCTAssertEqual(helloCallCount, 1)
    }

    func testLegacyNotFoundCompletesKnownEmptyConversationFromFreshSnapshot() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: [
                .conversationBackwardPaging,
            ]))],
            sessions: [.success(snapshot(runID: run, title: "Seed", latestSequence: 0))],
            events: [ScriptedCall(result: .success(.conversationNotFound))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            )
        )
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await gateway.waitForEventsCallCount(1) }
        await subscription.send(.sessionList(
            snapshot(runID: run, title: "Fresh", latestSequence: 0)
        ))
        let live = try await conversationState(matching: { $0.phase == .live }, runtime)

        XCTAssertEqual(live.projectionRunID, run)
        XCTAssertEqual(live.projectionGeneration, 4)
        XCTAssertEqual(live.cursor?.afterSequence, 0)
        XCTAssertEqual(live.latestSequence, 0)
        XCTAssertTrue(live.events.isEmpty)

        await subscription.send(.conversationEvents(
            page(runID: run, events: [event(1)], latestSequence: 1)
        ))
        let advanced = try await conversationState(matching: {
            $0.phase == .live && $0.cursor?.afterSequence == 1
        }, runtime)
        XCTAssertEqual(advanced.events.map(\.sequence), [1])
        XCTAssertEqual(advanced.latestSequence, 1)
        await coordinator.suspend()
    }

    func testLegacyNotFoundRefusesNonemptyAndUnknownSnapshotConversations() async throws {
        for snapshotKind in ["nonempty", "unknown"] {
            let operations = OperationLog()
            let run = runID(snapshotKind == "nonempty" ? 2 : 3)
            var fresh = snapshot(
                runID: run,
                title: "Fresh",
                latestSequence: snapshotKind == "nonempty" ? 1 : 0
            )
            if snapshotKind == "unknown" {
                fresh.conversations = []
            }
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
                sessions: [.success(fresh)],
                events: [ScriptedCall(result: .success(.conversationNotFound))]
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                )
            )
            let runtime = await coordinator.openConversation(conversationID)

            await coordinator.connectIfNeeded()
            try await withTimeout { try await gateway.waitForEventsCallCount(1) }
            await subscription.send(.sessionList(fresh))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let rejected = await runtime.currentState()

            XCTAssertEqual(
                rejected.phase,
                .resnapshotRequired(.explicit),
                "Unexpected empty fallback for \(snapshotKind) conversation"
            )
            await coordinator.suspend()
        }
    }

    func testReadAcknowledgementIsSkippedWithoutAdvertisedCapability() async throws {
        let operations = OperationLog()
        let run = runID(4)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1), event(2)], latestSequence: 2)
            )))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            )
        )
        _ = await coordinator.openConversation(conversationID)
        await coordinator.connectIfNeeded()
        await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)

        let response = try await coordinator.acknowledgeConversationRead(
            RemoteConversationReadAcknowledgementRequest(
                conversationID: conversationID,
                projectionRunID: run,
                projectionGeneration: 4,
                observedThroughSequence: 2
            )
        )

        XCTAssertNil(response)
        let acknowledgements = await gateway.recordedReadAcknowledgements()
        XCTAssertEqual(acknowledgements.count, 0)
        await coordinator.suspend()
    }

    func testConversationFlagIsSentOnlyToAHostThatAdvertisesIt() async throws {
        let run = runID(4)
        let request = RemoteConversationFlagRequest(conversationID: conversationID, flagged: true)
        for (capabilities, expectsRequest) in [
            ([RemoteGatewayCapability](), false),
            ([.conversationFlag], true),
        ] {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: capabilities))],
                sessions: [.success(snapshot(runID: run, title: "Seed"))],
                events: []
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                )
            )
            let early = try await coordinator.setConversationFlag(request)
            XCTAssertNil(early)

            await coordinator.connectIfNeeded()
            await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let response = try await coordinator.setConversationFlag(request)

            XCTAssertEqual(response?.result, expectsRequest ? .updated : nil)
            let sent = await gateway.recordedConversationFlagRequests()
            XCTAssertEqual(sent, expectsRequest ? [request] : [])
            await coordinator.suspend()
        }
    }

    func testConversationCloseIsSentOnlyToAHostThatAdvertisesItFromADeviceThatMaySend() async throws {
        let run = runID(4)
        let request = RemoteConversationCloseRequest(conversationID: conversationID, stopIfBusy: true)
        for (capabilities, scopes, expectsRequest) in [
            ([RemoteGatewayCapability](), [RemoteDeviceScope.read, .send], false),
            ([.conversationClose], [.read], false),
            ([.conversationClose], [.read, .send], true),
        ] {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: capabilities))],
                sessions: [.success(snapshot(runID: run, title: "Seed"))],
                events: []
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                ),
                deviceScopes: scopes
            )
            let early = try await coordinator.closeConversation(request)
            XCTAssertNil(early)

            await coordinator.connectIfNeeded()
            await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let response = try await coordinator.closeConversation(request)

            XCTAssertEqual(response?.result, expectsRequest ? .closed : nil)
            let sent = await gateway.recordedConversationCloseRequests()
            XCTAssertEqual(sent, expectsRequest ? [request] : [])
            await coordinator.suspend()
        }
    }

    func testQueueUpdateAndInterruptAreSentOnlyToAHostThatAdvertisesInputControl() async throws {
        let run = runID(4)
        let turnEpoch = RemoteInputEpoch(bindingID: UUID(), counter: 3)
        let update = RemoteConversationQueueUpdateRequest(
            conversationID: conversationID, action: .remove, clientRequestID: "queued-1"
        )
        let interrupt = RemoteConversationInterruptRequest(conversationID: conversationID, expectedTurnEpoch: turnEpoch)
        for (capabilities, expectsRequests) in [
            ([RemoteGatewayCapability](), false),
            ([.conversationInputControl], true),
        ] {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: capabilities))],
                sessions: [.success(snapshot(runID: run, title: "Seed"))],
                events: []
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                ),
                deviceScopes: [.read, .send]
            )
            let earlyUpdate = try await coordinator.updateQueue(update)
            let earlyInterrupt = try await coordinator.interrupt(interrupt)
            XCTAssertNil(earlyUpdate)
            XCTAssertNil(earlyInterrupt)

            await coordinator.connectIfNeeded()
            await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let updateResponse = try await coordinator.updateQueue(update)
            let interruptResponse = try await coordinator.interrupt(interrupt)

            XCTAssertEqual(updateResponse?.result, expectsRequests ? .updated : nil)
            XCTAssertEqual(interruptResponse?.result, expectsRequests ? .accepted : nil)
            let sentUpdates = await gateway.recordedQueueUpdateRequests()
            let sentInterrupts = await gateway.recordedInterruptRequests()
            XCTAssertEqual(sentUpdates, expectsRequests ? [update] : [])
            XCTAssertEqual(sentInterrupts, expectsRequests ? [interrupt] : [])
            await coordinator.suspend()
        }
    }

    func testDraftReleaseIsSentOnlyToAHostThatAdvertisesIt() async throws {
        let run = runID(4)
        let release = RemoteConversationLocalDraftReleaseRequest(
            conversationID: conversationID,
            expectedDraftEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 5)
        )
        for (capabilities, expectsRequest) in [
            ([RemoteGatewayCapability.conversationInputControl], false),
            ([.localDraftRelease], true),
        ] {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: capabilities))],
                sessions: [.success(snapshot(runID: run, title: "Seed"))],
                events: []
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                ),
                deviceScopes: [.read, .send]
            )
            let early = try await coordinator.releaseLocalDraft(release)
            XCTAssertNil(early)

            await coordinator.connectIfNeeded()
            await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let response = try await coordinator.releaseLocalDraft(release)

            XCTAssertEqual(response?.result, expectsRequest ? .released : nil)
            let sent = await gateway.recordedLocalDraftReleaseRequests()
            XCTAssertEqual(sent, expectsRequest ? [release] : [])
            await coordinator.suspend()
        }
    }

    func testWorkingTurnQueuesSendsWithoutReservingAndSurvivesQueueSnapshots() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let turnEpoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
            counter: 4
        )
        let control = RemoteConversationInputControl(
            turnEpoch: turnEpoch, canQueue: true, canSteer: true, canInterrupt: true
        )
        let sendGate = CancellationAwareGate()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: [.conversationInputControl]))],
            sessions: [.success(snapshot(runID: run, title: "REST seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [
                ScriptedCall(result: .success(.queued(position: 1)), gate: sendGate),
                ScriptedCall(result: .success(.accepted(epoch: turnEpoch))),
            ]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.read, .send],
            requestIDFactory: SequencedRequestIDFactory(values: ["request-one", "request-two"])
        )
        let dispatchWaiter = ControlledSendDispatchWaiter()
        await coordinator.setSendDispatchWaiter(dispatchWaiter)
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run, title: "Working", latestSequence: 1, inputControl: control
        )))
        let runtimeState = try await conversationState(
            matching: { $0.composerAuthority.canSend },
            runtime
        )
        let stamp = try XCTUnwrap(runtimeState.composerAuthority.stamp)
        XCTAssertEqual(stamp.deliveryMode, .queue)
        XCTAssertEqual(stamp.inputEpoch, turnEpoch)
        XCTAssertTrue(runtimeState.composerAuthority.canSteer)
        XCTAssertTrue(runtimeState.composerAuthority.canInterrupt)

        let first = await coordinator.sendMessage(
            conversationID: conversationID, text: "queue me", composerStamp: stamp
        )
        XCTAssertEqual(first, .enqueued(clientRequestID: "request-one"))
        // A running turn takes more than one message: no prompt reservation.
        var composerState = await runtime.currentState()
        XCTAssertNil(composerState.composerAuthority.gateFailure)
        XCTAssertEqual(composerState.composerAuthority.stamp?.deliveryMode, .queue)

        // The host's own queue acknowledgement broadcast must not cancel the
        // committed send while its turn is still running.
        await subscription.send(.sessionList(snapshot(
            runID: run, title: "Queued", latestSequence: 1,
            inputControl: RemoteConversationInputControl(
                turnEpoch: turnEpoch, canQueue: true, canSteer: true, canInterrupt: true,
                queuedMessages: [RemoteQueuedMessage(clientRequestID: "request-one", text: "queue me", enqueuedAt: Date())]
            )
        )))
        _ = try await conversationState(matching: { $0.composerAuthority.stamp?.streamSnapshotOrdinal == 2 }, runtime)
        await dispatchWaiter.open()
        try await withTimeout { try await gateway.waitForSendCallCount(1) }
        await sendGate.open()
        _ = try await reconciliationState(
            matching: { $0["request-one"]?.deliveryState == .pending(.queued(position: 1)) },
            runtime.sendReconciliation
        )
        let requests = await gateway.recordedSendRequests()
        XCTAssertEqual(requests.first?.deliveryMode, .queue)
        XCTAssertEqual(requests.first?.expectedInputEpoch, turnEpoch)

        // Steer reuses the turn stamp with a different mode.
        composerState = await runtime.currentState()
        let steerStamp = try XCTUnwrap(composerState.composerAuthority.stamp).withDeliveryMode(.steer)
        let second = await coordinator.sendMessage(
            conversationID: conversationID, text: "steer me", composerStamp: steerStamp
        )
        XCTAssertEqual(second, .enqueued(clientRequestID: "request-two"))
        await dispatchWaiter.open()
        try await withTimeout { try await gateway.waitForSendCallCount(2) }
        let steerRequests = await gateway.recordedSendRequests()
        XCTAssertEqual(steerRequests.last?.deliveryMode, .steer)

        // The turn ends: the queued record is still pending until the
        // transcript echoes it, and the composer turns into a prompt stamp.
        let promptEpoch = turnEpoch.next()
        await subscription.send(.sessionList(snapshot(
            runID: run, title: "Prompt", inputAvailability: .openPrompt(epoch: promptEpoch), latestSequence: 1,
            inputControl: RemoteConversationInputControl(canQueue: true)
        )))
        composerState = try await conversationState(matching: {
            $0.composerAuthority.stamp?.deliveryMode == .prompt
        }, runtime)
        XCTAssertEqual(composerState.composerAuthority.stamp?.inputEpoch, promptEpoch)
        XCTAssertFalse(composerState.composerAuthority.canInterrupt)
        await coordinator.suspend()
    }

    func testSteerIsRefusedLocallyWhenTheHostSaysTheMacUserIsTyping() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let turnEpoch = RemoteInputEpoch(bindingID: UUID(), counter: 4)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: [.conversationInputControl]))],
            sessions: [.success(snapshot(runID: run, title: "REST seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(operations: operations, connections: [.success(subscription)]),
            deviceScopes: [.read, .send]
        )
        let runtime = await coordinator.openConversation(conversationID)
        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run, title: "Working", latestSequence: 1,
            inputControl: RemoteConversationInputControl(turnEpoch: turnEpoch, canQueue: true, canSteer: false, canInterrupt: true)
        )))
        let runtimeState = try await conversationState(matching: { $0.composerAuthority.canSend }, runtime)
        let stamp = try XCTUnwrap(runtimeState.composerAuthority.stamp)
        XCTAssertFalse(runtimeState.composerAuthority.canSteer)
        let outcome = await coordinator.sendMessage(
            conversationID: conversationID, text: "steer", composerStamp: stamp.withDeliveryMode(.steer)
        )
        XCTAssertEqual(outcome, .notEnqueued(.inputUnavailable))
        let sent = await gateway.recordedSendRequests()
        XCTAssertEqual(sent, [])
        await coordinator.suspend()
    }

    func testSessionStartIsSentOnlyWhileLiveToAHostThatAdvertisesIt() async throws {
        let run = runID(4)
        let workspaceID = UUID()
        let optionsRequest = RemoteSessionStartOptionsRequest(workspaceID: workspaceID)
        let startRequest = RemoteSessionStartRequest(
            clientRequestID: "request-1", workspaceID: workspaceID, profileID: "claude", text: "Hi"
        )
        for (capabilities, expectsRequest) in [
            ([RemoteGatewayCapability.conversationFlag], false),
            ([.sessionStart], true),
        ] {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: capabilities))],
                sessions: [.success(snapshot(runID: run, title: "Seed"))],
                events: []
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                ),
                deviceScopes: [.read, .send]
            )
            let earlyOptions = try await coordinator.sessionStartOptions(optionsRequest)
            let earlyStart = try await coordinator.startSession(startRequest)
            XCTAssertNil(earlyOptions)
            XCTAssertNil(earlyStart)

            await coordinator.connectIfNeeded()
            await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let options = try await coordinator.sessionStartOptions(optionsRequest)
            let start = try await coordinator.startSession(startRequest)

            XCTAssertEqual(options?.permission, expectsRequest ? .allowed : nil)
            XCTAssertEqual(start?.result, expectsRequest ? .rejected(reason: .busy) : nil)
            let sent = await gateway.recordedSessionStartRequests()
            XCTAssertEqual(sent, expectsRequest ? [startRequest] : [])

            // Send access removed while a sheet is open: the start is
            // refused here, and the options still explain why.
            await coordinator.updateDeviceScopes([.read])
            let denied = try await coordinator.startSession(startRequest)
            XCTAssertEqual(denied?.result, expectsRequest ? .rejected(reason: .permissionDenied) : nil)
            let sentAfterDenial = await gateway.recordedSessionStartRequests()
            XCTAssertEqual(sentAfterDenial, sent)
            await coordinator.suspend()
        }
    }

    func testTaskCreateIsSentOnlyWhileLiveToAHostThatAdvertisesIt() async throws {
        let run = runID(4)
        let createRequest = RemoteTaskCreateRequest(
            clientRequestID: "request-1", workspaceID: UUID(), profileID: "codex", text: "Fix the composer"
        )
        for (capabilities, expectsRequest) in [
            ([RemoteGatewayCapability.sessionStart], false),
            ([.sessionStart, .taskCreate], true),
        ] {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: capabilities))],
                sessions: [.success(snapshot(runID: run, title: "Seed"))],
                events: []
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                ),
                deviceScopes: [.read, .send]
            )
            let earlyOptions = try await coordinator.taskCreateOptions(RemoteTaskCreateOptionsRequest())
            let earlyCreate = try await coordinator.createTask(createRequest)
            XCTAssertNil(earlyOptions)
            XCTAssertNil(earlyCreate)

            await coordinator.connectIfNeeded()
            await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let options = try await coordinator.taskCreateOptions(RemoteTaskCreateOptionsRequest())
            let create = try await coordinator.createTask(createRequest)
            XCTAssertEqual(options?.permission, expectsRequest ? .allowed : nil)
            XCTAssertEqual(create?.result, expectsRequest ? .rejected(reason: .busy, message: nil) : nil)
            let sent = await gateway.recordedTaskCreateRequests()
            XCTAssertEqual(sent, expectsRequest ? [createRequest] : [])

            // Send access removed while the sheet is open: the create is
            // refused here without asking the Mac.
            await coordinator.updateDeviceScopes([.read])
            let denied = try await coordinator.createTask(createRequest)
            XCTAssertEqual(denied?.result, expectsRequest ? .rejected(reason: .permissionDenied, message: nil) : nil)
            let sentAfterDenial = await gateway.recordedTaskCreateRequests()
            XCTAssertEqual(sentAfterDenial, sent)
            await coordinator.suspend()
        }
    }

    func testWorkspaceDoneIsSentOnlyToAHostThatAdvertisesIt() async throws {
        let run = runID(4)
        let request = RemoteWorkspaceDoneRequest(workspaceID: UUID(), done: true)
        for (capabilities, expectsRequest) in [
            ([RemoteGatewayCapability](), false),
            ([.workspaceDone], true),
        ] {
            let operations = OperationLog()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse(capabilities: capabilities))],
                sessions: [.success(snapshot(runID: run, title: "Seed"))],
                events: []
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(
                    operations: operations,
                    connections: [.success(subscription)]
                )
            )

            // Not live yet, so nothing is sent whatever the host supports.
            let early = try await coordinator.setWorkspaceDone(request)
            XCTAssertNil(early)

            await coordinator.connectIfNeeded()
            await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            let response = try await coordinator.setWorkspaceDone(request)

            XCTAssertEqual(response?.result, expectsRequest ? .updated : nil)
            let sent = await gateway.recordedWorkspaceDoneRequests()
            XCTAssertEqual(sent, expectsRequest ? [request] : [])
            await coordinator.suspend()
        }
    }

    func testConversationBuffersLivePageBeforeRESTAndResnapshotsFromNilCursor() async throws {
        let operations = OperationLog()
        let firstRESTGate = CancellationAwareGate()
        let firstRun = runID(1)
        let secondRun = runID(2)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: firstRun, title: "Seed"))],
            events: [
                ScriptedCall(
                    result: .success(.page(
                        page(runID: firstRun, events: [event(1)], latestSequence: 1)
                    )),
                    gate: firstRESTGate
                ),
                ScriptedCall(
                    result: .success(.page(
                        page(runID: secondRun, events: [event(1)], latestSequence: 1)
                    ))
                ),
            ]
        )
        let subscription = ScriptedSubscription()
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(subscription)]
        )
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        do {
            try await withTimeout { try await gateway.waitForEventsCallCount(1) }
        } catch {
            XCTFail("Initial REST request was not installed: \(error)")
            throw error
        }
        do {
            try await withTimeout { try await subscription.waitForReceiveCount(1) }
        } catch {
            XCTFail("Initial stream receive was not installed: \(error)")
            throw error
        }
        await subscription.send(.sessionList(snapshot(runID: firstRun, title: "Fresh")))
        await subscription.send(.conversationEvents(
            page(runID: firstRun, events: [event(2)], latestSequence: 2)
        ))
        do {
            // The third receive begins only after both queued stream messages
            // have been handled, so this test deterministically exercises a
            // live page buffered before the gated REST response returns.
            try await withTimeout { try await subscription.waitForReceiveCount(3) }
        } catch {
            XCTFail("Buffered live page was not processed before REST: \(error)")
            throw error
        }
        await firstRESTGate.open()

        let initialRuntimeState: ConversationRuntime.State
        do {
            initialRuntimeState = try await conversationState(
                matching: { $0.phase == .live && $0.cursor?.afterSequence == 2 },
                runtime
            )
        } catch {
            XCTFail("Buffered live page did not drain after REST: \(error)")
            throw error
        }
        var runtimeState = initialRuntimeState
        XCTAssertEqual(runtimeState.events.map(\.sequence), [1, 2])
        var eventCursors = await gateway.recordedEventCursors()
        XCTAssertEqual(eventCursors, [nil])

        await subscription.send(.resnapshotRequired(conversationID: conversationID))
        do {
            try await withTimeout { try await gateway.waitForEventsCallCount(2) }
        } catch {
            XCTFail("Resnapshot REST request was not installed: \(error)")
            throw error
        }
        do {
            runtimeState = try await conversationState(
                matching: { $0.phase == .live && $0.projectionRunID == secondRun },
                runtime
            )
        } catch {
            XCTFail("Resnapshot page did not become live: \(error)")
            throw error
        }
        XCTAssertEqual(runtimeState.events.map(\.sequence), [1])
        eventCursors = await gateway.recordedEventCursors()
        XCTAssertEqual(eventCursors, [nil, nil])

        await coordinator.suspend()
    }

    func testLiveTextFollowsTheStreamInOrderAndEndsWithItsConnection() async throws {
        let fixture = try await makeBackgroundFixture()
        let runtime = fixture.conversation
        let conversationID = conversationID
        func liveText(
            _ text: String, serial: Int = 1, rows: [String] = [], in conversation: RemoteConversationID? = nil
        ) -> CompatibleGatewayStreamMessage {
            .conversationLiveText(RemoteConversationLiveText(
                conversationID: conversation ?? conversationID,
                text: .init(id: .init(session: "process-1", serial: serial), text: text, rowEventIDs: rows)
            ))
        }
        var state = try await conversationState(matching: { $0.phase == .live }, runtime)
        let firstGeneration = state.connectionGeneration

        // A text of another conversation is not this one's.
        await fixture.subscription.send(liveText("Not ours", in: RemoteConversationID(rawValue: UUID())))
        await fixture.subscription.send(liveText("The sky"))
        state = try await conversationState(matching: { $0.liveText != nil }, runtime)
        XCTAssertEqual(state.liveText?.text, "The sky")
        XCTAssertEqual(state.events.map(\.sequence), [1])

        // The ended form.
        await fixture.subscription.send(.conversationLiveText(.init(conversationID: conversationID, text: nil)))
        _ = try await conversationState(matching: { $0.liveText == nil }, runtime)

        // The connection ends during a text: the text ends with it.
        await fixture.subscription.send(liveText("Half a sen", serial: 2))
        _ = try await conversationState(matching: { $0.liveText?.id.serial == 2 }, runtime)
        await fixture.subscription.close()
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        state = await runtime.currentState()
        XCTAssertNil(state.liveText)

        // The Mac gives the new connection the text of now. The frame
        // that names its row comes before the row.
        _ = try await conversationState(
            matching: { $0.phase == .live && $0.connectionGeneration > firstGeneration }, runtime
        )
        await fixture.replacement.send(liveText("Half a sentence", serial: 2))
        _ = try await conversationState(matching: { $0.liveText?.text == "Half a sentence" }, runtime)
        await fixture.replacement.send(liveText("Half a sentence.", serial: 2, rows: ["event-2"]))
        await fixture.replacement.send(.conversationEvents(
            page(runID: runID(1), events: [event(2)], latestSequence: 2)
        ))
        state = try await conversationState(matching: { $0.events.count == 2 }, runtime)
        XCTAssertEqual(state.liveText?.rowEventIDs, ["event-2"])

        await fixture.coordinator.suspend()
        state = await runtime.currentState()
        XCTAssertNil(state.liveText)
    }

    func testShortBackgroundReturnKeepsSocketGenerationAndTranscriptAfterPong() async throws {
        let pingGate = CancellationAwareGate()
        let subscription = ScriptedSubscription(pingGate: pingGate)
        let fixture = try await makeBackgroundFixture(subscription: subscription)
        let before = await fixture.coordinator.currentState()
        let transcriptBefore = await fixture.conversation.currentState()
        let stamp = try XCTUnwrap(transcriptBefore.composerAuthority.stamp)

        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await subscription.waitForPingCount(1) }
        await fixture.coordinator.resume(lifecycleSequence: 3)
        await fixture.coordinator.connectIfNeeded()
        let checking = await fixture.coordinator.currentState()
        XCTAssertEqual(checking.phase, .checkingConnection)
        let refused = await fixture.coordinator.sendMessage(
            conversationID: conversationID, text: "wait for verification", composerStamp: stamp
        )
        XCTAssertEqual(refused, .notEnqueued(.coordinatorNotLive))

        // A buffered snapshot must not unlock sends before the pong arrives.
        let updated = snapshot(runID: runID(1), title: "Updated during background")
        await subscription.send(.sessionList(updated))
        try await withTimeout { try await subscription.waitForReceiveCount(3) }
        let stillChecking = await fixture.coordinator.currentState()
        XCTAssertEqual(stillChecking.phase, .checkingConnection)
        await pingGate.open()
        let after = try await coordinatorState(matching: { $0.phase == .live }, fixture.coordinator)
        XCTAssertEqual(after.connectionGeneration, before.connectionGeneration)
        let transcriptAfter = await fixture.conversation.currentState()
        XCTAssertEqual(transcriptAfter.events, transcriptBefore.events)
        XCTAssertEqual(transcriptAfter.cursor, transcriptBefore.cursor)
        let sessions = await fixture.coordinator.sessionProjection()
        let sessionState = await sessions.currentState()
        XCTAssertEqual(sessionState.snapshot, updated)
        let operations = await fixture.operations.values()
        XCTAssertEqual(operations.filter { $0 == "connect" }.count, 1)
        XCTAssertEqual(operations.filter { $0 == "sessions" }.count, 1)
        let pingCount = await subscription.pingCount()
        XCTAssertEqual(pingCount, 1)
        await fixture.coordinator.suspend()
    }

    func testLongBackgroundReturnReconnectsWithoutProbingOldSocket() async throws {
        let clock = LifecycleTestClock()
        let fixture = try await makeBackgroundFixture(clock: clock)
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        clock.advance(by: .seconds(11))
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        let pingCount = await fixture.subscription.pingCount()
        XCTAssertEqual(pingCount, 0)
        let closed = await fixture.subscription.isClosed()
        XCTAssertTrue(closed)
        let state = await fixture.coordinator.currentState()
        XCTAssertEqual(state.phase, .awaitingFreshSessionSnapshot)
        await fixture.coordinator.suspend()
    }

    func testMissedBackgroundCallbackStillUsesSceneTimeOnReturn() async throws {
        let clock = LifecycleTestClock()
        let fixture = try await makeBackgroundFixture(clock: clock)
        let sceneTime = clock.now()
        clock.advance(by: .seconds(11))
        await fixture.coordinator.resume(lifecycleSequence: 2, backgroundedAt: sceneTime)
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        let pingCount = await fixture.subscription.pingCount()
        XCTAssertEqual(pingCount, 0)
        await fixture.coordinator.suspend()
    }

    func testEnterBackgroundReportsTheRemainingGraceOnlyWhileRetaining() async throws {
        let clock = LifecycleTestClock()
        let pingGate = CancellationAwareGate()
        let subscription = ScriptedSubscription(pingGate: pingGate)
        let fixture = try await makeBackgroundFixture(subscription: subscription, clock: clock)
        let first = await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        XCTAssertEqual(first, .seconds(10))

        // A second switch during the still-unanswered probe keeps the
        // original deadline.
        clock.advance(by: .seconds(4))
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await subscription.waitForPingCount(1) }
        let second = await fixture.coordinator.enterBackground(lifecycleSequence: 3)
        XCTAssertEqual(second, .seconds(6))

        // A stale event and a suspended stream report nothing to hold for.
        let stale = await fixture.coordinator.enterBackground(lifecycleSequence: 3)
        XCTAssertNil(stale)
        await pingGate.open()
        await fixture.coordinator.suspend()
        let suspended = await fixture.coordinator.enterBackground(lifecycleSequence: 4)
        XCTAssertNil(suspended)
    }

    func testBackgroundDuringExpiredStreamTeardownStopsReplacementUntilForeground() async throws {
        let clock = LifecycleTestClock()
        let closeGate = CancellationAwareGate()
        let fixture = try await makeBackgroundFixture(
            subscription: ScriptedSubscription(closeGate: closeGate), clock: clock
        )
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        clock.advance(by: .seconds(11))
        let resume = Task { await fixture.coordinator.resume(lifecycleSequence: 2) }
        try await withTimeout { try await fixture.subscription.waitForCloseCount(1) }
        let background = Task { await fixture.coordinator.enterBackground(lifecycleSequence: 3) }
        try await withTimeout {
            while await fixture.coordinator.currentState().connectionGeneration < 3 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        await closeGate.open()
        await resume.value
        _ = await background.value
        await fixture.coordinator.connectIfNeeded()
        let state = await fixture.coordinator.currentState()
        XCTAssertEqual(state.phase, .suspended)
        let operations = await fixture.operations.values()
        XCTAssertEqual(operations.filter { $0 == "connect" }.count, 1)
        await fixture.coordinator.resume(lifecycleSequence: 4)
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        await fixture.coordinator.suspend()
    }

    func testForegroundProbeTimeoutReconnectsAndIgnoresLatePong() async throws {
        let pingGate = CancellationAwareGate()
        let deadline = ControlledSleeper()
        let fixture = try await makeBackgroundFixture(
            subscription: ScriptedSubscription(pingGate: pingGate), probeSleeper: deadline
        )
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await deadline.waitForRequestCount(1) }
        await deadline.advance()
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        await pingGate.open()
        let state = await fixture.coordinator.currentState()
        XCTAssertEqual(state.phase, .awaitingFreshSessionSnapshot)
        let operations = await fixture.operations.values()
        XCTAssertEqual(operations.filter { $0 == "connect" }.count, 2)
        await fixture.coordinator.suspend()
    }

    func testFailedForegroundProbeReconnectsOnce() async throws {
        let fixture = try await makeBackgroundFixture(
            subscription: ScriptedSubscription(pingFailure: GatewayFailure.network(reason: .connectionLost))
        )
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        let operations = await fixture.operations.values()
        XCTAssertEqual(operations.filter { $0 == "connect" }.count, 2)
        await fixture.coordinator.suspend()
    }

    func testUncancelledProbeReportingCancellationReconnects() async throws {
        let fixture = try await makeBackgroundFixture(
            subscription: ScriptedSubscription(pingFailure: CancellationError())
        )
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        await fixture.coordinator.suspend()
    }

    func testDisconnectWhileBackgroundedWaitsForForegroundBeforeReconnect() async throws {
        let fixture = try await makeBackgroundFixture()
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.subscription.close()
        _ = try await coordinatorState(matching: { $0.phase == .suspended }, fixture.coordinator)
        let operations = await fixture.operations.values()
        XCTAssertEqual(operations.filter { $0 == "connect" }.count, 1)
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        await fixture.coordinator.suspend()
    }

    func testReceiveFailureDuringProbeGivesReplacementStreamNewBackgroundGrace() async throws {
        let clock = LifecycleTestClock()
        let pingGate = CancellationAwareGate()
        let fixture = try await makeBackgroundFixture(
            subscription: ScriptedSubscription(pingGate: pingGate), clock: clock
        )
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await fixture.subscription.waitForPingCount(1) }
        await fixture.subscription.close()
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        await fixture.replacement.send(.sessionList(snapshot(runID: runID(1), title: "Reconnected")))
        let reconnected = try await coordinatorState(matching: { $0.phase == .live }, fixture.coordinator)

        clock.advance(by: .seconds(11))
        await fixture.coordinator.enterBackground(lifecycleSequence: 3)
        await fixture.coordinator.resume(lifecycleSequence: 4)
        try await withTimeout { try await fixture.replacement.waitForPingCount(1) }
        let resumed = try await coordinatorState(matching: { $0.phase == .live }, fixture.coordinator)
        XCTAssertEqual(resumed.connectionGeneration, reconnected.connectionGeneration)
        let operations = await fixture.operations.values()
        XCTAssertEqual(operations.filter { $0 == "connect" }.count, 2)
        await fixture.coordinator.suspend()
    }

    func testOlderSceneCallbacksCannotBackgroundAnActiveConnection() async throws {
        let fixture = try await makeBackgroundFixture()
        await fixture.coordinator.resume(lifecycleSequence: 2)
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.coordinator.resume(lifecycleSequence: 3)
        let state = await fixture.coordinator.currentState()
        XCTAssertEqual(state.phase, .live)
        let pingCount = await fixture.subscription.pingCount()
        XCTAssertEqual(pingCount, 0)
        await fixture.coordinator.suspend()
    }

    func testBackgroundDuringProbeCancelsItWithoutExtendingUnverifiedGrace() async throws {
        let clock = LifecycleTestClock()
        let pingGate = CancellationAwareGate()
        let fixture = try await makeBackgroundFixture(
            subscription: ScriptedSubscription(pingGate: pingGate), clock: clock
        )
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        await fixture.coordinator.resume(lifecycleSequence: 2)
        try await withTimeout { try await fixture.subscription.waitForPingCount(1) }
        await fixture.coordinator.enterBackground(lifecycleSequence: 3)
        await pingGate.open()
        clock.advance(by: .seconds(11))
        await fixture.coordinator.resume(lifecycleSequence: 4)
        try await withTimeout { try await fixture.replacement.waitForReceiveCount(1) }
        let pingCount = await fixture.subscription.pingCount()
        XCTAssertEqual(pingCount, 1)
        let state = await fixture.coordinator.currentState()
        XCTAssertEqual(state.phase, .awaitingFreshSessionSnapshot)
        await fixture.coordinator.suspend()
    }

    func testZeroBackgroundGraceSuspendsImmediately() async throws {
        let fixture = try await makeBackgroundFixture(grace: .zero)
        await fixture.coordinator.enterBackground(lifecycleSequence: 1)
        let state = await fixture.coordinator.currentState()
        XCTAssertEqual(state.phase, .suspended)
        let closed = await fixture.subscription.isClosed()
        XCTAssertTrue(closed)
    }

    func testSceneTransitionsDoNotReviveTerminalAuthorizationFailure() async throws {
        let operations = OperationLog()
        let coordinator = ConnectionCoordinator(
            gateway: ScriptedGateway(operations: operations, hello: [.failure(.unauthenticated(code: .unauthorized, message: nil))]),
            eventStream: ScriptedEventStream(operations: operations, connections: [])
        )
        await coordinator.connectIfNeeded()
        let terminal = try await coordinatorState(matching: { $0.phase == .requiresAuthentication }, coordinator)
        await coordinator.enterBackground(lifecycleSequence: 1)
        await coordinator.resume(lifecycleSequence: 2)
        let after = await coordinator.currentState()
        XCTAssertEqual(after.phase, terminal.phase)
        let calls = await operations.values()
        XCTAssertEqual(calls, ["hello"])
        await coordinator.suspend()
    }

    func testSuspendClosesStreamAndKeepsReadableSessionSnapshot() async throws {
        let operations = OperationLog()
        let seed = snapshot(runID: runID(1), title: "Seed")
        let fresh = snapshot(runID: runID(1), title: "Fresh")
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(seed)]
        )
        let subscription = ScriptedSubscription()
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(subscription)]
        )
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(fresh))
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)

        await coordinator.suspend()

        let subscriptionClosed = await subscription.isClosed()
        let coordinatorState = await coordinator.currentState()
        XCTAssertTrue(subscriptionClosed)
        XCTAssertEqual(coordinatorState.phase, .suspended)
        let sessions = await coordinator.sessionProjection()
        let sessionState = await sessions.currentState()
        XCTAssertEqual(sessionState.phase, .suspended)
        XCTAssertEqual(sessionState.snapshot, fresh)
    }

    func testOverlappingRestartsOnlyStartTheNewestReplacementConnection() async throws {
        let operations = OperationLog()
        let closeGate = CancellationAwareGate()
        let firstSubscription = ScriptedSubscription(closeGate: closeGate)
        let replacementSubscription = ScriptedSubscription()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [
                .success(RemoteGatewayHelloResponse()),
                .success(RemoteGatewayHelloResponse()),
            ],
            sessions: [
                .success(snapshot(runID: runID(1), title: "Seed")),
                .success(snapshot(runID: runID(2), title: "Replacement seed")),
            ]
        )
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(firstSubscription), .success(replacementSubscription)]
        )
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await firstSubscription.waitForReceiveCount(1) }

        let olderRestart = Task { await coordinator.restart() }
        try await withTimeout { try await firstSubscription.waitForCloseCount(1) }
        let newerRestart = Task { await coordinator.restart() }
        await closeGate.open()
        await olderRestart.value
        await newerRestart.value

        try await withTimeout { try await replacementSubscription.waitForReceiveCount(1) }
        let operationValues = await operations.values()
        XCTAssertEqual(operationValues.filter { $0 == "connect" }.count, 2)
        let state = await coordinator.currentState()
        XCTAssertEqual(state.connectionGeneration, 4)

        await coordinator.suspend()
    }

    func testSuspendWinsOverAnInFlightRestartAndDoesNotLaunchAReplacement() async throws {
        let operations = OperationLog()
        let closeGate = CancellationAwareGate()
        let firstSubscription = ScriptedSubscription(closeGate: closeGate)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: runID(1), title: "Seed"))]
        )
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(firstSubscription)]
        )
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await firstSubscription.waitForReceiveCount(1) }

        let restart = Task { await coordinator.restart() }
        try await withTimeout { try await firstSubscription.waitForCloseCount(1) }
        let suspend = Task { await coordinator.suspend() }
        await closeGate.open()
        await restart.value
        await suspend.value

        let operationValues = await operations.values()
        XCTAssertEqual(operationValues.filter { $0 == "connect" }.count, 1)
        let state = await coordinator.currentState()
        XCTAssertEqual(state.phase, .suspended)
    }

    func testResumeWinsOverAnInFlightSuspendAndLaunchesOneReplacement() async throws {
        let operations = OperationLog()
        let closeGate = CancellationAwareGate()
        let firstSubscription = ScriptedSubscription(closeGate: closeGate)
        let replacementSubscription = ScriptedSubscription()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [
                .success(RemoteGatewayHelloResponse()),
                .success(RemoteGatewayHelloResponse()),
            ],
            sessions: [
                .success(snapshot(runID: runID(1), title: "Seed")),
                .success(snapshot(runID: runID(2), title: "Replacement seed")),
            ]
        )
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(firstSubscription), .success(replacementSubscription)]
        )
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await firstSubscription.waitForReceiveCount(1) }

        let suspend = Task { await coordinator.suspend() }
        try await withTimeout { try await firstSubscription.waitForCloseCount(1) }
        let resume = Task { await coordinator.resume(lifecycleSequence: 1) }
        await closeGate.open()
        await suspend.value
        await resume.value

        try await withTimeout { try await replacementSubscription.waitForReceiveCount(1) }
        let operationValues = await operations.values()
        XCTAssertEqual(operationValues.filter { $0 == "connect" }.count, 2)
        let state = await coordinator.currentState()
        XCTAssertNotEqual(state.phase, .suspended)

        await coordinator.suspend()
    }

    func testReopeningUsesConfirmedHistoryAndFetchesOnlyNewEvents() async throws {
        let operations = OperationLog()
        let newPageGate = CancellationAwareGate()
        let run = runID(1)
        var hello = RemoteGatewayHelloResponse()
        hello.capabilities += [.conversationBackwardPaging]
        let latest: UInt64 = 451
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(hello)],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: [event(1)], latestSequence: 1)
                ))),
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: (UInt64(2)...201).map { event($0) }, latestSequence: latest)
                )), gate: newPageGate),
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: (UInt64(202)...401).map { event($0) }, latestSequence: latest)
                ))),
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: (402...latest).map { event($0) }, latestSequence: latest)
                ))),
                ScriptedCall(result: .success(.resnapshotRequired)),
                ScriptedCall(result: .success(.page(
                    page(runID: runID(2), events: [event(900)], latestSequence: 900)
                ))),
            ]
        )
        let subscription = ScriptedSubscription()
        let stream = ScriptedEventStream(operations: operations, connections: [.success(subscription)])
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)
        let first = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await gateway.waitForEventsCallCount(1) }
        await coordinator.catchUpTaskForTesting(conversationID)?.value
        let firstState = await first.currentState()
        let history = try XCTUnwrap(firstState.reopenHistory)
        await coordinator.closeConversation(conversationID)

        let reopened = await coordinator.openConversation(conversationID, history: history)
        try await withTimeout { try await gateway.waitForEventsCallCount(2) }
        let loading = await reopened.currentState()
        XCTAssertEqual(loading.events.map(\.sequence), [1])
        XCTAssertEqual(loading.phase, .catchingUp)
        XCTAssertNil(loading.pageConfirmedAt)
        let requests = await gateway.recordedEventRequests()
        XCTAssertEqual(requests.map(\.backward), [.latest, nil])
        XCTAssertEqual(requests.last?.cursor?.afterSequence, 1)

        await newPageGate.open()
        await coordinator.catchUpTaskForTesting(conversationID)?.value
        let live = await reopened.currentState()
        XCTAssertEqual(live.events.map(\.sequence), Array(1...latest))
        let resumedRequests = await gateway.recordedEventRequests()
        XCTAssertEqual(resumedRequests.compactMap { $0.cursor?.afterSequence }, [1, 201, 401])
        XCTAssertEqual(live.phase, .live)
        let secondHistory = try XCTUnwrap(live.reopenHistory)
        await coordinator.closeConversation(conversationID)
        let rebuilt = await coordinator.openConversation(conversationID, history: secondHistory)
        await coordinator.catchUpTaskForTesting(conversationID)?.value
        let replacement = await rebuilt.currentState()
        XCTAssertEqual(replacement.events.map(\.sequence), [900])
        XCTAssertEqual(replacement.projectionRunID, runID(2))
        let rebuiltRequests = await gateway.recordedEventRequests()
        XCTAssertEqual(rebuiltRequests.suffix(2).map(\.backward), [nil, .latest])

        let operationValues = await operations.values()
        XCTAssertEqual(operationValues.filter { $0 == "connect" }.count, 1)
        await coordinator.suspend()
    }

    func testClosingConversationWhileRESTIsInFlightDetachesItsRuntime() async throws {
        let operations = OperationLog()
        let restGate = CancellationAwareGate()
        let run = runID(1)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(
                result: .success(.page(
                    page(runID: run, events: [event(1)], latestSequence: 1)
                )),
                gate: restGate
            ), ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))]
        )
        let subscription = ScriptedSubscription()
        let stream = ScriptedEventStream(
            operations: operations,
            connections: [.success(subscription)]
        )
        let coordinator = ConnectionCoordinator(gateway: gateway, eventStream: stream)
        let retiredRuntime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await gateway.waitForEventsCallCount(1) }
        await coordinator.closeConversation(conversationID)
        await restGate.open()

        let detachedProjection = await coordinator.conversationProjection(for: conversationID)
        XCTAssertNil(detachedProjection)
        let retiredState = await retiredRuntime.currentState()
        XCTAssertEqual(retiredState.phase, .suspended)
        XCTAssertEqual(retiredState.events, [])

        let replacementRuntime = await coordinator.openConversation(conversationID)
        XCTAssertFalse(retiredRuntime === replacementRuntime)
        await coordinator.suspend()
    }

    func testCapableHostOpensAtTailThenLoadsOneOlderPageWithExclusiveCursor() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: [event(7), event(8), event(9), event(10)], latestSequence: 10)
                ))),
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: [event(4), event(5), event(6)], latestSequence: 10)
                ))),
            ]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            eventsPageLimit: 4
        )
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        var runtimeState = try await conversationState(
            matching: { $0.phase == .live && $0.oldestObservedSequence == 7 },
            runtime
        )
        XCTAssertEqual(runtimeState.events.map(\.sequence), [7, 8, 9, 10])
        XCTAssertTrue(runtimeState.hasOlder)

        await coordinator.loadOlder(conversationID)
        runtimeState = try await conversationState(
            matching: { $0.oldestObservedSequence == 4 && !$0.isLoadingOlder },
            runtime
        )
        XCTAssertEqual(runtimeState.events.map(\.sequence), [4, 5, 6, 7, 8, 9, 10])
        XCTAssertEqual(runtimeState.cursor?.afterSequence, 10)

        let requests = await gateway.recordedEventRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].backward, .latest)
        XCTAssertNil(requests[0].cursor)
        XCTAssertEqual(requests[0].limit, 4)
        guard case .before(let olderCursor) = requests[1].backward else {
            return XCTFail("Expected an explicit backward-before request")
        }
        XCTAssertEqual(olderCursor.beforeSequence, 7)
        XCTAssertEqual(olderCursor.projectionRunID, run)
        XCTAssertEqual(olderCursor.projectionGeneration, 4)

        await coordinator.suspend()
    }

    func testTailCompletionRepairsStreamPageArrivingAtCompletionBoundary() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let completionGate = CancellationAwareGate()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [
                ScriptedCall(result: .success(.page(page(runID: run, events: [event(7), event(8)], latestSequence: 8)))),
                ScriptedCall(result: .success(.page(page(runID: run, events: [event(9)], latestSequence: 9)))),
            ]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(operations: operations, connections: [.success(subscription)])
        )
        await coordinator.setCatchUpCompletionWaiter { try? await completionGate.wait() }
        let runtime = await coordinator.openConversation(conversationID)
        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh", latestSequence: 8)))
        try await withTimeout { try await completionGate.waitForEntry() }
        try await withTimeout { try await subscription.waitForReceiveCount(2) }

        await subscription.send(.conversationEvents(page(runID: run, events: [event(9)], latestSequence: 9)))
        try await withTimeout { try await subscription.waitForReceiveCount(3) }
        await completionGate.open()

        let state = try await conversationState(matching: { $0.phase == .live && $0.cursor?.afterSequence == 9 }, runtime)
        let requests = await gateway.recordedEventRequests()
        XCTAssertEqual(state.events.map(\.sequence), [7, 8, 9])
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].backward, .latest)
        XCTAssertNil(requests[1].backward)
        XCTAssertEqual(requests[1].cursor?.afterSequence, 8)
        await coordinator.suspend()
    }

    func testCanceledCatchUpResponseAndFailureCannotAffectReplacement() async throws {
        let oldRun = runID(1)
        let newRun = runID(2)
        let outcomes: [Result<CompatibleGatewayEventsResponse, GatewayFailure>] = [
            .success(.page(page(runID: oldRun, events: [event(1)], latestSequence: 1))),
            .failure(.unauthenticated(code: .credentialInvalid, message: nil)),
        ]
        for outcome in outcomes {
            let operations = OperationLog()
            let oldGate = CancellationAwareGate(ignoresCancellation: true)
            let replacementGate = CancellationAwareGate()
            let gateway = ScriptedGateway(
                operations: operations,
                hello: [.success(RemoteGatewayHelloResponse())],
                sessions: [.success(snapshot(runID: oldRun, title: "Seed"))],
                events: [
                    ScriptedCall(result: outcome, gate: oldGate),
                    ScriptedCall(result: .success(.page(page(runID: newRun, events: [event(7), event(8)], latestSequence: 8))), gate: replacementGate),
                ]
            )
            let subscription = ScriptedSubscription()
            let coordinator = ConnectionCoordinator(
                gateway: gateway,
                eventStream: ScriptedEventStream(operations: operations, connections: [.success(subscription)])
            )
            let runtime = await coordinator.openConversation(conversationID)
            await coordinator.connectIfNeeded()
            try await withTimeout { try await subscription.waitForReceiveCount(1) }
            await subscription.send(.sessionList(snapshot(runID: oldRun, title: "Fresh")))
            _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
            try await withTimeout { try await oldGate.waitForEntry() }
            let retiredTask = await coordinator.catchUpTaskForTesting(conversationID)
            XCTAssertNotNil(retiredTask)

            await subscription.send(.resnapshotRequired(conversationID: conversationID))
            try await withTimeout { try await replacementGate.waitForEntry() }
            await oldGate.open()
            await retiredTask?.value

            let awaitingReplacement = await runtime.currentState()
            let connection = await coordinator.currentState()
            let isClosed = await subscription.isClosed()
            XCTAssertEqual(awaitingReplacement.phase, .catchingUp)
            XCTAssertNil(awaitingReplacement.projectionRunID)
            XCTAssertTrue(awaitingReplacement.events.isEmpty)
            XCTAssertEqual(connection.phase, .live)
            XCTAssertFalse(isClosed)

            await replacementGate.open()
            let repaired = try await conversationState(matching: { $0.phase == .live && $0.projectionRunID == newRun }, runtime)
            XCTAssertEqual(repaired.events.map(\.sequence), [7, 8])
            let requests = await gateway.recordedEventRequests()
            XCTAssertEqual(requests.count, 2)
            await coordinator.suspend()
        }
    }

    func testHostWithoutBackwardCapabilityFallsBackToForwardInitialCatchUp() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let hello = RemoteGatewayHelloResponse(capabilities: [
            .browserCookiePairing,
            .nativeBearerPairing,
        ])
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(hello)],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1), event(2)], latestSequence: 2)
            )))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            )
        )
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        let runtimeState = try await conversationState(
            matching: { $0.phase == .live && $0.cursor?.afterSequence == 2 },
            runtime
        )
        XCTAssertEqual(runtimeState.events.map(\.sequence), [1, 2])

        let requests = await gateway.recordedEventRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertNil(requests[0].backward)
        XCTAssertNil(requests[0].cursor)

        await coordinator.suspend()
    }

    func testClosingConversationDuringOlderRESTIgnoresLateCompletion() async throws {
        let operations = OperationLog()
        let olderGate = CancellationAwareGate()
        let run = runID(1)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: [event(7), event(8)], latestSequence: 8)
                ))),
                ScriptedCall(
                    result: .success(.page(
                        page(runID: run, events: [event(4), event(5), event(6)], latestSequence: 8)
                    )),
                    gate: olderGate
                ),
            ]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            )
        )
        let retiredRuntime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        _ = try await conversationState(
            matching: { $0.phase == .live && $0.oldestObservedSequence == 7 },
            retiredRuntime
        )

        await coordinator.loadOlder(conversationID)
        try await withTimeout { try await gateway.waitForEventsCallCount(2) }
        await coordinator.closeConversation(conversationID)
        await olderGate.open()

        let activeProjection = await coordinator.conversationProjection(for: conversationID)
        XCTAssertNil(activeProjection)
        let retiredState = await retiredRuntime.currentState()
        XCTAssertEqual(retiredState.phase, .suspended)
        XCTAssertEqual(retiredState.events.map(\.sequence), [7, 8])
        XCTAssertFalse(retiredState.isLoadingOlder)

        await coordinator.suspend()
    }

    func testUnknownOnlyOlderAutoContinuationStopsAtBoundedEightPages() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let unknownPages = (0..<8).map { index -> ScriptedCall<CompatibleGatewayEventsResponse> in
            let upper = UInt64(39 - index * 3)
            let events = ((upper - 2)...upper).map { sequence in
                CompatibleConversationEvent.unknown(
                    conversationID: conversationID,
                    sequence: sequence,
                    kind: "future_optional_event"
                )
            }
            return ScriptedCall(result: .success(.page(
                page(runID: run, events: events, latestSequence: 41)
            )))
        }
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse())],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(40), event(41)], latestSequence: 41)
            )))] + unknownPages
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            eventsPageLimit: 3
        )
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(runID: run, title: "Fresh")))
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        _ = try await conversationState(
            matching: { $0.phase == .live && $0.oldestObservedSequence == 40 },
            runtime
        )

        await coordinator.loadOlder(conversationID)
        try await withTimeout { try await gateway.waitForEventsCallCount(9) }
        let runtimeState = try await conversationState(
            matching: { $0.oldestObservedSequence == 16 && !$0.isLoadingOlder },
            runtime
        )
        XCTAssertEqual(runtimeState.events.map(\.sequence), [40, 41])
        XCTAssertTrue(runtimeState.hasOlder)
        let requests = await gateway.recordedEventRequests()
        XCTAssertEqual(requests.count, 9)

        await coordinator.suspend()
    }

    func testSendSizeLimitUsesExactEncodedRequestAndRefusalReleasesClaim() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
            counter: UInt64.max
        )
        // An intentionally nonstandard length catches preflight code that
        // estimates the body using a placeholder UUID instead of the real ID.
        let requestID = "size-check-" + String(repeating: "id", count: 300)
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(operations: operations, connections: [.success(subscription)]),
            deviceScopes: [.read, .send],
            requestIDFactory: FixedRequestIDFactory(value: requestID)
        )
        let runtime = await coordinator.openConversation(conversationID)
        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Ready",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let ready = try await conversationState(matching: { $0.composerAuthority.canSend }, runtime)
        let stamp = try XCTUnwrap(ready.composerAuthority.stamp)
        let unsupported = await coordinator.sendMessage(
            conversationID: conversationID, text: "inspect",
            attachments: [.init(filename: "notes.txt", data: Data("notes".utf8))], composerStamp: stamp)
        XCTAssertEqual(unsupported, .notEnqueued(.attachmentsUnsupported))
        var boundaryRequest = RemoteMessageSendRequest(
            conversationID: conversationID,
            clientRequestID: requestID,
            expectedInputEpoch: epoch,
            text: ""
        )
        for prefix in ["ASCII", String(repeating: "🐈", count: 10_000), String(repeating: "\n\"\\", count: 9_000)] {
            boundaryRequest.text = prefix
            let overhead = try GatewayClient.encodedMessageSendRequest(boundaryRequest).count
            boundaryRequest.text += String(repeating: "a", count: RemoteGatewayProtocol.maximumRequestBodyBytes - overhead)
            XCTAssertEqual(
                try GatewayClient.encodedMessageSendRequest(boundaryRequest).count,
                RemoteGatewayProtocol.maximumRequestBodyBytes
            )
            let outcome = await coordinator.sendMessage(
                conversationID: conversationID,
                text: boundaryRequest.text + "a",
                composerStamp: stamp
            )
            XCTAssertEqual(outcome, .notEnqueued(.messageTooLarge))
            let records = await runtime.sendReconciliation.currentState()
            XCTAssertTrue(records.records.isEmpty, "An oversized send must not create an optimistic row")
            let requests = await gateway.recordedSendRequests()
            XCTAssertTrue(requests.isEmpty)
        }

        let accepted = await coordinator.sendMessage(
            conversationID: conversationID,
            text: boundaryRequest.text,
            composerStamp: stamp
        )
        XCTAssertEqual(accepted, .enqueued(clientRequestID: requestID))
        try await withTimeout { try await gateway.waitForSendCallCount(1) }
        let sent = await gateway.recordedSendRequests()
        XCTAssertEqual(sent, [boundaryRequest])
        await coordinator.suspend()
    }

    func testSendUsesFreshStreamAuthorityReservesOnceAndKeepsAcceptedPending() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
            counter: 4
        )
        let sendGate = CancellationAwareGate()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "REST seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)), gate: sendGate)]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.read, .send],
            requestIDFactory: FixedRequestIDFactory(value: "request-one")
        )
        let dispatchWaiter = ControlledSendDispatchWaiter()
        await coordinator.setSendDispatchWaiter(dispatchWaiter)
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let runtimeState = try await conversationState(
            matching: { $0.composerAuthority.canSend },
            runtime
        )
        let stamp = try XCTUnwrap(runtimeState.composerAuthority.stamp)
        let sendConversationID = conversationID

        async let firstOutcome = coordinator.sendMessage(
            conversationID: sendConversationID,
            text: "hello",
            composerStamp: stamp
        )
        async let secondOutcome = coordinator.sendMessage(
            conversationID: sendConversationID,
            text: "hello again",
            composerStamp: stamp
        )
        let firstResolved = await firstOutcome
        let secondResolved = await secondOutcome
        let outcomes = [firstResolved, secondResolved]
        XCTAssertEqual(outcomes.filter {
            $0 == .enqueued(clientRequestID: "request-one")
        }.count, 1)
        XCTAssertEqual(outcomes.filter {
            $0 == .notEnqueued(.sendAlreadyReserved)
        }.count, 1)

        let pending = await runtime.sendReconciliation.currentState()
        XCTAssertEqual(pending["request-one"]?.deliveryState, .pending(.awaitingResponse))
        var composerState = await runtime.currentState()
        XCTAssertEqual(
            composerState.composerAuthority.gateFailure,
            .sendAlreadyReserved
        )
        await dispatchWaiter.open()
        try await withTimeout { try await gateway.waitForSendCallCount(1) }
        let requests = await gateway.recordedSendRequests()
        XCTAssertEqual(requests.first?.expectedInputEpoch, epoch)
        XCTAssertEqual(requests.first?.clientRequestID, "request-one")

        await sendGate.open()
        _ = try await reconciliationState(
            matching: { $0["request-one"]?.deliveryState == .pending(.accepted) },
            runtime.sendReconciliation
        )
        composerState = await runtime.currentState()
        XCTAssertEqual(
            composerState.composerAuthority.gateFailure,
            .sendAlreadyReserved
        )

        let nextEpoch = epoch.next()
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Next prompt",
            inputAvailability: .openPrompt(epoch: nextEpoch),
            latestSequence: 1
        )))
        composerState = try await conversationState(matching: {
            $0.composerAuthority.canSend
                && $0.composerAuthority.stamp?.inputEpoch == nextEpoch
        }, runtime)
        XCTAssertNil(composerState.composerAuthority.gateFailure)
        await coordinator.suspend()
    }

    func testAttachmentsPreserveBytesAndEpochWhileConcurrentSendIsRejected() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
            counter: 4
        )
        let sendGate = CancellationAwareGate()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: [.messageAttachments]))],
            sessions: [.success(snapshot(runID: run, title: "REST seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)), gate: sendGate)]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.read, .send],
            requestIDFactory: FixedRequestIDFactory(value: "request-one")
        )
        let dispatchWaiter = ControlledSendDispatchWaiter()
        await coordinator.setSendDispatchWaiter(dispatchWaiter)
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let runtimeState = try await conversationState(
            matching: { $0.composerAuthority.canSend },
            runtime
        )
        let stamp = try XCTUnwrap(runtimeState.composerAuthority.stamp)
        let sendConversationID = conversationID

        async let firstOutcome = coordinator.sendMessage(
            conversationID: sendConversationID,
            text: "",
            attachments: [.init(filename: "notes.txt", data: Data("exact bytes".utf8))],
            composerStamp: stamp
        )
        async let secondOutcome = coordinator.sendMessage(
            conversationID: sendConversationID,
            text: "",
            attachments: [.init(filename: "notes.txt", data: Data("exact bytes".utf8))],
            composerStamp: stamp
        )
        let firstResolved = await firstOutcome
        let secondResolved = await secondOutcome
        let outcomes = [firstResolved, secondResolved]
        XCTAssertEqual(outcomes.filter {
            $0 == .enqueued(clientRequestID: "request-one")
        }.count, 1)
        XCTAssertEqual(outcomes.filter {
            $0 == .notEnqueued(.sendAlreadyReserved)
        }.count, 1)

        let pending = await runtime.sendReconciliation.currentState()
        XCTAssertEqual(pending["request-one"]?.deliveryState, .pending(.awaitingResponse))
        var composerState = await runtime.currentState()
        XCTAssertEqual(
            composerState.composerAuthority.gateFailure,
            .sendAlreadyReserved
        )
        await dispatchWaiter.open()
        try await withTimeout { try await gateway.waitForSendCallCount(1) }
        let requests = await gateway.recordedSendRequests()
        XCTAssertEqual(requests.first?.attachments.first?.data, Data("exact bytes".utf8))
        XCTAssertEqual(requests.first?.text, "")
        XCTAssertEqual(requests.first?.expectedInputEpoch, epoch)
        XCTAssertEqual(requests.first?.clientRequestID, "request-one")

        await sendGate.open()
        _ = try await reconciliationState(
            matching: { $0["request-one"]?.deliveryState == .pending(.accepted) },
            runtime.sendReconciliation
        )
        composerState = await runtime.currentState()
        XCTAssertEqual(
            composerState.composerAuthority.gateFailure,
            .sendAlreadyReserved
        )

        let nextEpoch = epoch.next()
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Next prompt",
            inputAvailability: .openPrompt(epoch: nextEpoch),
            latestSequence: 1
        )))
        composerState = try await conversationState(matching: {
            $0.composerAuthority.canSend
                && $0.composerAuthority.stamp?.inputEpoch == nextEpoch
        }, runtime)
        XCTAssertNil(composerState.composerAuthority.gateFailure)
        await coordinator.suspend()
    }

    func testClosingConversationAfterEnqueueDoesNotRevokeDispatchAndReattachesLedger() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "ABABABAB-ABAB-ABAB-ABAB-ABABABABABAB")!,
            counter: 8
        )
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "REST seed"))],
            events: [
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: [event(1)], latestSequence: 1)
                ))),
                ScriptedCall(result: .success(.page(
                    page(runID: run, events: [], latestSequence: 1)
                ))),
            ],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.read, .send],
            requestIDFactory: FixedRequestIDFactory(value: "close-after-enqueue")
        )
        let dispatchWaiter = ControlledSendDispatchWaiter()
        await coordinator.setSendDispatchWaiter(dispatchWaiter)
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let ready = try await conversationState(
            matching: { $0.composerAuthority.canSend },
            runtime
        )
        let stamp = try XCTUnwrap(ready.composerAuthority.stamp)

        let outcome = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "survive sheet close",
            composerStamp: stamp
        )
        XCTAssertEqual(
            outcome,
            .enqueued(clientRequestID: "close-after-enqueue")
        )
        try await withTimeout { try await dispatchWaiter.waitForWaiterCount(1) }

        await coordinator.closeConversation(conversationID)
        let closedProjection = await coordinator.conversationProjection(for: conversationID)
        XCTAssertNil(closedProjection)
        let retainedLedger = await runtime.sendReconciliation.currentState()
        XCTAssertEqual(
            retainedLedger["close-after-enqueue"]?.deliveryState,
            .pending(.awaitingResponse)
        )
        var sendRequests = await gateway.recordedSendRequests()
        XCTAssertTrue(sendRequests.isEmpty)

        await dispatchWaiter.open()
        try await withTimeout { try await gateway.waitForSendCallCount(1) }
        _ = try await reconciliationState(
            matching: {
                $0["close-after-enqueue"]?.deliveryState == .pending(.accepted)
            },
            runtime.sendReconciliation
        )
        sendRequests = await gateway.recordedSendRequests()
        XCTAssertEqual(sendRequests.count, 1)

        let reattached = await coordinator.openConversation(conversationID)
        XCTAssertTrue(reattached === runtime)
        try await withTimeout { try await gateway.waitForEventsCallCount(2) }
        _ = try await conversationState(matching: { $0.phase == .live }, reattached)
        let reattachedLedger = await reattached.sendReconciliation.currentState()
        XCTAssertEqual(
            reattachedLedger["close-after-enqueue"]?.deliveryState,
            .pending(.accepted)
        )
        sendRequests = await gateway.recordedSendRequests()
        XCTAssertEqual(sendRequests.count, 1)
        await coordinator.suspend()
    }

    func testQuestionAnswerRequiresCurrentCapabilityResponseAndEpoch() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "CDCDCDCD-CDCD-CDCD-CDCD-CDCDCDCDCDCD")!,
            counter: 4
        )
        let interactionID = RemotePendingInteraction.ID(rawValue: "question-current")
        let questions = [RemoteInteractionQuestion(
            id: "0",
            header: "Choice",
            question: "Which one?",
            options: [
                .init(id: "0", label: "First"),
                .init(id: "1", label: "Second"),
            ]
        )]
        let interaction = RemotePendingInteraction(
            id: interactionID,
            kind: .question,
            prompt: "Choose one",
            inputEpoch: epoch,
            presentedAt: Date(timeIntervalSince1970: 1),
            questions: questions,
            responseID: "response-current"
        )
        let presented: CompatibleConversationEvent = .known(ConversationEvent(
            conversationID: conversationID,
            sequence: 1,
            eventID: "question-presented",
            timestamp: Date(timeIntervalSince1970: 1),
            provider: .claude,
            payload: .interactionPresented(interaction)
        ))
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: [.questionAnswers]))],
            sessions: [.success(snapshot(runID: run, title: "REST seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [presented], latestSequence: 1)
            )))],
            questionAnswers: [.success(.submitted)]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.read, .send]
        )
        let runtime = await coordinator.openConversation(conversationID)
        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .pendingInteraction(interactionIDs: [interactionID]),
            latestSequence: 1
        )))
        _ = try await conversationState(matching: { $0.phase == .live }, runtime)

        // REST catch-up can finish before the fresh session snapshot grants
        // the coordinator authority to send the answer.
        _ = try await coordinatorState(matching: { $0.phase == .live }, coordinator)
        let request = RemoteQuestionAnswerRequest(
            conversationID: conversationID,
            interactionID: interactionID,
            responseID: "response-current",
            expectedInputEpoch: epoch,
            clientRequestID: "answer-1",
            answers: [RemoteInteractionAnswer(questionID: "0", selectedOptionIDs: ["1"])]
        )
        let submitted = try await coordinator.answerQuestion(request)
        XCTAssertEqual(submitted, .submitted)
        var stale = request
        stale.expectedInputEpoch = epoch.next()
        let rejected = try await coordinator.answerQuestion(stale)
        XCTAssertEqual(rejected, .rejected(reason: .epochMismatch))
        let recorded = await gateway.recordedQuestionAnswers()
        XCTAssertEqual(recorded, [request])
        await coordinator.suspend()
    }

    func testExactStreamEchoWinsAndLateResponseCannotInvalidateNewSnapshot() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!,
            counter: 1
        )
        let sendGate = CancellationAwareGate()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)), gate: sendGate)]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.send],
            requestIDFactory: FixedRequestIDFactory(value: "echo-first")
        )
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let ready = try await conversationState(matching: { $0.composerAuthority.canSend }, runtime)
        let stamp = try XCTUnwrap(ready.composerAuthority.stamp)
        _ = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "same text",
            composerStamp: stamp
        )
        try await withTimeout { try await gateway.waitForSendCallCount(1) }

        await subscription.send(.conversationEvents(page(
            runID: run,
            events: [userEvent(2, clientRequestID: "echo-first")],
            latestSequence: 2
        )))
        _ = try await reconciliationState(
            matching: { $0["echo-first"]?.deliveryState == .confirmed(sequence: 2) },
            runtime.sendReconciliation
        )
        let nextEpoch = epoch.next()
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "New epoch",
            inputAvailability: .openPrompt(epoch: nextEpoch),
            latestSequence: 2
        )))
        _ = try await conversationState(matching: {
            $0.composerAuthority.stamp?.inputEpoch == nextEpoch
        }, runtime)
        let stateRecorder = ConversationStateRecorder()
        let stateStream = await runtime.states()
        let observation = Task {
            for await state in stateStream {
                await stateRecorder.record(state)
            }
        }
        defer { observation.cancel() }
        try await withTimeout { try await stateRecorder.waitForCount(1) }

        await sendGate.open()
        try await withTimeout { try await stateRecorder.waitForCount(2) }
        let recordedState = await stateRecorder.latest()
        let afterLateResponse = try XCTUnwrap(recordedState)
        XCTAssertEqual(
            afterLateResponse.composerAuthority.stamp?.inputEpoch,
            nextEpoch,
            "A response for the prior stream snapshot must not invalidate fresh authority"
        )

        let staleOutcome = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "stale",
            composerStamp: stamp
        )
        XCTAssertEqual(
            staleOutcome,
            .notEnqueued(.staleComposerAuthority)
        )
        await coordinator.suspend()
    }

    func testSuspendingAfterDispatchMarksUncertainWithoutRetry() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
        )
        let sendGate = CancellationAwareGate()
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)), gate: sendGate)]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.send],
            requestIDFactory: FixedRequestIDFactory(value: "background-send")
        )
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let ready = try await conversationState(matching: { $0.composerAuthority.canSend }, runtime)
        let stamp = try XCTUnwrap(ready.composerAuthority.stamp)
        _ = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "background",
            composerStamp: stamp
        )
        try await withTimeout { try await gateway.waitForSendCallCount(1) }

        await coordinator.suspend()

        let reconciliation = await runtime.sendReconciliation.currentState()
        XCTAssertEqual(reconciliation["background-send"]?.deliveryState, .uncertain)
        let sendRequests = await gateway.recordedSendRequests()
        XCTAssertEqual(sendRequests.count, 1)
    }

    func testFreshSnapshotBeforeDispatchPreservesCommittedTextAsOperationFailure() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!
        )
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.send],
            requestIDFactory: FixedRequestIDFactory(value: "predispatch-stale")
        )
        let dispatchWaiter = ControlledSendDispatchWaiter()
        await coordinator.setSendDispatchWaiter(dispatchWaiter)
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let ready = try await conversationState(matching: { $0.composerAuthority.canSend }, runtime)
        let stamp = try XCTUnwrap(ready.composerAuthority.stamp)
        let outcome = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "preserve this text",
            composerStamp: stamp
        )
        XCTAssertEqual(outcome, .enqueued(clientRequestID: "predispatch-stale"))

        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "New authority",
            inputAvailability: .openPrompt(epoch: epoch.next()),
            latestSequence: 1
        )))
        let failed = try await reconciliationState(
            matching: { $0["predispatch-stale"]?.deliveryState == .operationFailed },
            runtime.sendReconciliation
        )
        XCTAssertEqual(failed["predispatch-stale"]?.text, "preserve this text")
        var sendRequests = await gateway.recordedSendRequests()
        XCTAssertTrue(sendRequests.isEmpty)

        await dispatchWaiter.open()
        await Task.yield()
        sendRequests = await gateway.recordedSendRequests()
        XCTAssertTrue(sendRequests.isEmpty)
        await coordinator.suspend()
    }

    func testCapacityRefusalRollsBackReservationAndRequestIDClaim() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE")!
        )
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [ScriptedCall(result: .success(.accepted(epoch: epoch)))]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.send],
            requestIDFactory: FixedRequestIDFactory(value: "capacity-reuse")
        )
        let dispatchWaiter = ControlledSendDispatchWaiter()
        await coordinator.setSendDispatchWaiter(dispatchWaiter)
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Fresh",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        let ready = try await conversationState(matching: { $0.composerAuthority.canSend }, runtime)
        let stamp = try XCTUnwrap(ready.composerAuthority.stamp)

        for index in 0..<SendReconciliation.maximumUnresolvedRecords {
            let admission = await runtime.sendReconciliation.enqueue(
                clientRequestID: "existing-\(index)",
                text: "existing"
            )
            XCTAssertNotNil(admission)
        }
        let refused = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "first attempt",
            composerStamp: stamp
        )
        XCTAssertEqual(refused, .notEnqueued(.tooManyUnresolvedSends))
        var reconciliation = await runtime.sendReconciliation.currentState()
        XCTAssertNil(reconciliation["capacity-reuse"])

        await runtime.sendReconciliation.apply(
            .rejected(reason: .epochMismatch),
            clientRequestID: "existing-0"
        )
        await runtime.sendReconciliation.dismiss(clientRequestID: "existing-0")

        let accepted = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "second attempt",
            composerStamp: stamp
        )
        XCTAssertEqual(accepted, .enqueued(clientRequestID: "capacity-reuse"))
        reconciliation = await runtime.sendReconciliation.currentState()
        XCTAssertEqual(reconciliation["capacity-reuse"]?.text, "second attempt")
        await dispatchWaiter.open()
        try await withTimeout { try await gateway.waitForSendCallCount(1) }
        await coordinator.suspend()
    }

    func testRequestIDCollisionMintsAnotherIDWithoutTouchingExistingLedger() async throws {
        let operations = OperationLog()
        let run = runID(1)
        let epoch = RemoteInputEpoch(
            bindingID: UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
        )
        let gateway = ScriptedGateway(
            operations: operations,
            hello: [.success(RemoteGatewayHelloResponse(capabilities: []))],
            sessions: [.success(snapshot(runID: run, title: "Seed"))],
            events: [ScriptedCall(result: .success(.page(
                page(runID: run, events: [event(1)], latestSequence: 1)
            )))],
            sends: [
                ScriptedCall(result: .success(.accepted(epoch: epoch))),
                ScriptedCall(result: .success(.accepted(epoch: epoch.next()))),
            ]
        )
        let subscription = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: gateway,
            eventStream: ScriptedEventStream(
                operations: operations,
                connections: [.success(subscription)]
            ),
            deviceScopes: [.send],
            requestIDFactory: SequencedRequestIDFactory(values: [
                "collision", "collision", "second-id",
            ])
        )
        let runtime = await coordinator.openConversation(conversationID)

        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "First",
            inputAvailability: .openPrompt(epoch: epoch),
            latestSequence: 1
        )))
        var ready = try await conversationState(matching: { $0.composerAuthority.canSend }, runtime)
        var stamp = try XCTUnwrap(ready.composerAuthority.stamp)
        let first = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "first",
            composerStamp: stamp
        )
        XCTAssertEqual(
            first,
            .enqueued(clientRequestID: "collision")
        )
        _ = try await reconciliationState(
            matching: { $0["collision"]?.deliveryState == .pending(.accepted) },
            runtime.sendReconciliation
        )

        await subscription.send(.sessionList(snapshot(
            runID: run,
            title: "Second",
            inputAvailability: .openPrompt(epoch: epoch.next()),
            latestSequence: 1
        )))
        ready = try await conversationState(matching: {
            $0.composerAuthority.stamp?.inputEpoch == epoch.next()
        }, runtime)
        stamp = try XCTUnwrap(ready.composerAuthority.stamp)
        let second = await coordinator.sendMessage(
            conversationID: conversationID,
            text: "second",
            composerStamp: stamp
        )
        XCTAssertEqual(second, .enqueued(clientRequestID: "second-id"))
        try await withTimeout { try await gateway.waitForSendCallCount(2) }

        let reconciliation = await runtime.sendReconciliation.currentState()
        XCTAssertEqual(reconciliation["collision"]?.text, "first")
        XCTAssertEqual(reconciliation["second-id"]?.text, "second")
        await coordinator.suspend()
    }

    private struct BackgroundFixture {
        let coordinator: ConnectionCoordinator
        let conversation: ConversationRuntime
        let subscription: ScriptedSubscription
        let replacement: ScriptedSubscription
        let operations: OperationLog
    }

    private func makeBackgroundFixture(
        subscription: ScriptedSubscription = ScriptedSubscription(),
        clock: LifecycleTestClock = LifecycleTestClock(),
        grace: Duration = .seconds(10),
        probeSleeper: any ConnectionSleeping = ContinuousConnectionSleeper()
    ) async throws -> BackgroundFixture {
        let operations = OperationLog()
        let epoch = RemoteInputEpoch(bindingID: UUID(), counter: 1)
        let seed = snapshot(runID: runID(1), title: "Ready", inputAvailability: .openPrompt(epoch: epoch), latestSequence: 1)
        let replacement = ScriptedSubscription()
        let coordinator = ConnectionCoordinator(
            gateway: ScriptedGateway(
                operations: operations,
                hello: Array(repeating: .success(RemoteGatewayHelloResponse()), count: 3),
                sessions: Array(repeating: .success(seed), count: 3),
                events: Array(repeating: ScriptedCall(result: .success(.page(
                    page(runID: runID(1), events: [event(1)], latestSequence: 1)
                ))), count: 3)
            ),
            eventStream: ScriptedEventStream(operations: operations, connections: [
                .success(subscription), .success(replacement), .success(ScriptedSubscription()),
            ]),
            deviceScopes: [.read, .send],
            backgroundGracePeriod: grace,
            foregroundProbeSleeper: probeSleeper,
            lifecycleNow: { clock.now() }
        )
        let conversation = await coordinator.openConversation(conversationID)
        await coordinator.connectIfNeeded()
        try await withTimeout { try await subscription.waitForReceiveCount(1) }
        await subscription.send(.sessionList(seed))
        _ = try await conversationState(matching: { $0.composerAuthority.canSend }, conversation)
        return BackgroundFixture(coordinator: coordinator, conversation: conversation,
                                 subscription: subscription, replacement: replacement, operations: operations)
    }

    private func coordinatorState(
        matching predicate: @escaping @Sendable (ConnectionCoordinator.State) -> Bool,
        _ coordinator: ConnectionCoordinator
    ) async throws -> ConnectionCoordinator.State {
        try await withTimeout {
            let states = await coordinator.states()
            for await state in states where predicate(state) {
                return state
            }
            throw TestFailure.streamFinished
        }
    }

    private func conversationState(
        matching predicate: @escaping @Sendable (ConversationRuntime.State) -> Bool,
        _ runtime: ConversationRuntime
    ) async throws -> ConversationRuntime.State {
        try await withTimeout {
            let states = await runtime.states()
            for await state in states where predicate(state) {
                return state
            }
            throw TestFailure.streamFinished
        }
    }

    private func reconciliationState(
        matching predicate: @escaping @Sendable (SendReconciliationState) -> Bool,
        _ reconciliation: SendReconciliation
    ) async throws -> SendReconciliationState {
        try await withTimeout {
            let states = await reconciliation.states()
            for await state in states where predicate(state) {
                return state
            }
            throw TestFailure.streamFinished
        }
    }

    private func withTimeout<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                // Xcode runs the Domain, App, and UI bundles concurrently on
                // the remote simulator. Keep the failure bounded without
                // treating three seconds of host contention as a deadlock.
                try await ContinuousClock().sleep(for: .seconds(10))
                throw TestFailure.timedOut
            }
            let value = try await group.next()!
            group.cancelAll()
            return value
        }
    }

    private func snapshot(
        runID: RemoteProjectionRunID,
        title: String,
        inputAvailability: CompatibleInputAvailability = .unavailable(reason: .known(.working)),
        latestSequence: UInt64 = 2,
        inputControl: RemoteConversationInputControl? = nil
    ) -> CompatibleSessionListSnapshot {
        CompatibleSessionListSnapshot(
            projectionRunID: runID,
            conversations: [
                CompatibleConversationSummary(
                    conversationID: conversationID,
                    provider: .codex,
                    title: title,
                    placement: RemoteConversationPlacement(),
                    cwd: nil,
                    state: .ready,
                    inputAvailability: inputAvailability,
                    inputControl: inputControl,
                    projectionGeneration: 4,
                    latestSequence: latestSequence,
                    updatedAt: Date(timeIntervalSince1970: 100)
                ),
            ],
            generatedAt: Date(timeIntervalSince1970: 101)
        )
    }

    private func page(
        runID: RemoteProjectionRunID,
        events: [CompatibleConversationEvent],
        latestSequence: UInt64
    ) -> CompatibleConversationEventPage {
        CompatibleConversationEventPage(
            conversationID: conversationID,
            projectionRunID: runID,
            projectionGeneration: 4,
            events: events,
            latestSequence: latestSequence,
            firstAvailableSequence: 1,
            historyTruncated: false
        )
    }

    private func event(_ sequence: UInt64) -> CompatibleConversationEvent {
        .known(ConversationEvent(
            conversationID: conversationID,
            sequence: sequence,
            eventID: "event-\(sequence)",
            timestamp: Date(timeIntervalSince1970: TimeInterval(sequence)),
            provider: .codex,
            payload: .assistantMessage(ConversationAssistantMessagePayload(
                text: "message \(sequence)",
                phase: .final
            ))
        ))
    }

    private func userEvent(
        _ sequence: UInt64,
        clientRequestID: String
    ) -> CompatibleConversationEvent {
        .known(ConversationEvent(
            conversationID: conversationID,
            sequence: sequence,
            eventID: "user-event-\(sequence)",
            timestamp: Date(timeIntervalSince1970: TimeInterval(sequence)),
            provider: .codex,
            payload: .userMessage(ConversationUserMessagePayload(
                text: "same text",
                origin: .unknown,
                clientRequestID: clientRequestID
            ))
        ))
    }

    private func runID(_ suffix: UInt8) -> RemoteProjectionRunID {
        RemoteProjectionRunID(rawValue: UUID(uuid: (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix
        )))
    }

    private var conversationID: RemoteConversationID {
        RemoteConversationID(
            rawValue: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        )
    }
}

private struct ScriptedCall<Value: Sendable>: Sendable {
    var result: Result<Value, GatewayFailure>
    var gate: CancellationAwareGate?

    init(result: Result<Value, GatewayFailure>, gate: CancellationAwareGate? = nil) {
        self.result = result
        self.gate = gate
    }
}

private actor ConversationStateRecorder {
    private var states: [ConversationRuntime.State] = []
    private let records = CallCounter()

    func record(_ state: ConversationRuntime.State) async {
        states.append(state)
        await records.increment()
    }

    func waitForCount(_ count: Int) async throws {
        try await records.wait(for: count)
    }

    func latest() -> ConversationRuntime.State? {
        states.last
    }
}

private actor ScriptedGateway: GatewayClientProtocol {
    private let operations: OperationLog
    private var helloScripts: [ScriptedCall<RemoteGatewayHelloResponse>]
    private var sessionScripts: [ScriptedCall<CompatibleSessionListSnapshot>]
    private var eventScripts: [ScriptedCall<CompatibleGatewayEventsResponse>]
    private var sendScripts: [ScriptedCall<RemoteMessageSendResult>]
    private var questionAnswerScripts: [ScriptedCall<RemoteQuestionAnswerResult>]
    private var eventCursors: [ConversationEventCursor?] = []
    private var eventRequests: [RemoteGatewayEventsRequest] = []
    private let eventCalls = CallCounter()
    private let sendCalls = CallCounter()
    private var helloCalls = 0
    private var sendRequests: [RemoteMessageSendRequest] = []
    private var questionAnswerRequests: [RemoteQuestionAnswerRequest] = []
    private var readAcknowledgements: [RemoteConversationReadAcknowledgementRequest] = []
    private var workspaceDoneRequests: [RemoteWorkspaceDoneRequest] = []
    private var conversationFlagRequests: [RemoteConversationFlagRequest] = []
    private var conversationCloseRequests: [RemoteConversationCloseRequest] = []
    private var queueUpdateRequests: [RemoteConversationQueueUpdateRequest] = []
    private var interruptRequests: [RemoteConversationInterruptRequest] = []
    private var localDraftReleaseRequests: [RemoteConversationLocalDraftReleaseRequest] = []
    private var sessionStartRequests: [RemoteSessionStartRequest] = []
    private var taskCreateRequests: [RemoteTaskCreateRequest] = []

    init(
        operations: OperationLog,
        hello: [Result<RemoteGatewayHelloResponse, GatewayFailure>],
        sessions: [Result<CompatibleSessionListSnapshot, GatewayFailure>] = [],
        events: [ScriptedCall<CompatibleGatewayEventsResponse>] = [],
        sends: [ScriptedCall<RemoteMessageSendResult>] = [],
        questionAnswers: [Result<RemoteQuestionAnswerResult, GatewayFailure>] = []
    ) {
        self.operations = operations
        helloScripts = hello.map { ScriptedCall(result: $0) }
        sessionScripts = sessions.map { ScriptedCall(result: $0) }
        eventScripts = events
        sendScripts = sends
        questionAnswerScripts = questionAnswers.map { ScriptedCall(result: $0) }
    }

    func hello() async throws -> RemoteGatewayHelloResponse {
        helloCalls += 1
        await operations.append("hello")
        return try await execute(helloScripts.removeFirst())
    }

    func pair(_ request: RemoteGatewayPairRequest) async throws -> RemoteGatewayPairResponse {
        throw GatewayFailure.invalidResponse
    }

    func sessions() async throws -> CompatibleSessionListSnapshot {
        await operations.append("sessions")
        return try await execute(sessionScripts.removeFirst())
    }

    func events(
        conversationID: RemoteConversationID,
        cursor: ConversationEventCursor?,
        limit: Int?
    ) async throws -> CompatibleGatewayEventsResponse {
        eventCursors.append(cursor)
        eventRequests.append(RemoteGatewayEventsRequest(
            conversationID: conversationID,
            cursor: cursor,
            limit: limit
        ))
        await eventCalls.increment()
        return try await execute(eventScripts.removeFirst())
    }

    func events(
        _ request: RemoteGatewayEventsRequest
    ) async throws -> CompatibleGatewayEventsResponse {
        eventCursors.append(request.cursor)
        eventRequests.append(request)
        await eventCalls.increment()
        return try await execute(eventScripts.removeFirst())
    }

    func send(_ request: RemoteMessageSendRequest) async throws -> RemoteMessageSendResult {
        sendRequests.append(request)
        await sendCalls.increment()
        return try await execute(sendScripts.removeFirst())
    }

    func answerQuestion(
        _ request: RemoteQuestionAnswerRequest
    ) async throws -> RemoteQuestionAnswerResult {
        questionAnswerRequests.append(request)
        return try await execute(questionAnswerScripts.removeFirst())
    }

    func acknowledgeConversationRead(
        _ request: RemoteConversationReadAcknowledgementRequest
    ) async throws -> RemoteConversationReadAcknowledgementResponse {
        readAcknowledgements.append(request)
        return RemoteConversationReadAcknowledgementResponse(result: .acknowledged)
    }

    func setWorkspaceDone(
        _ request: RemoteWorkspaceDoneRequest
    ) async throws -> RemoteWorkspaceDoneResponse {
        workspaceDoneRequests.append(request)
        return RemoteWorkspaceDoneResponse(result: .updated)
    }

    func setConversationFlag(
        _ request: RemoteConversationFlagRequest
    ) async throws -> RemoteConversationFlagResponse {
        conversationFlagRequests.append(request)
        return RemoteConversationFlagResponse(result: .updated)
    }

    func closeConversation(
        _ request: RemoteConversationCloseRequest
    ) async throws -> RemoteConversationCloseResponse {
        conversationCloseRequests.append(request)
        return RemoteConversationCloseResponse(result: .closed)
    }

    func updateQueue(
        _ request: RemoteConversationQueueUpdateRequest
    ) async throws -> RemoteConversationQueueUpdateResponse {
        queueUpdateRequests.append(request)
        return RemoteConversationQueueUpdateResponse(result: .updated)
    }

    func interrupt(
        _ request: RemoteConversationInterruptRequest
    ) async throws -> RemoteConversationInterruptResponse {
        interruptRequests.append(request)
        return RemoteConversationInterruptResponse(result: .accepted)
    }

    func releaseLocalDraft(
        _ request: RemoteConversationLocalDraftReleaseRequest
    ) async throws -> RemoteConversationLocalDraftReleaseResponse {
        localDraftReleaseRequests.append(request)
        return RemoteConversationLocalDraftReleaseResponse(result: .released)
    }

    func sessionStartOptions(
        _ request: RemoteSessionStartOptionsRequest
    ) async throws -> RemoteSessionStartOptionsResponse {
        RemoteSessionStartOptionsResponse(permission: .allowed, workspace: .available)
    }

    func startSession(
        _ request: RemoteSessionStartRequest
    ) async throws -> RemoteSessionStartResponse {
        sessionStartRequests.append(request)
        return RemoteSessionStartResponse(result: .rejected(reason: .busy))
    }

    func taskCreateOptions(
        _ request: RemoteTaskCreateOptionsRequest
    ) async throws -> RemoteTaskCreateOptionsResponse {
        RemoteTaskCreateOptionsResponse(permission: .allowed)
    }

    func createTask(
        _ request: RemoteTaskCreateRequest
    ) async throws -> RemoteTaskCreateResponse {
        taskCreateRequests.append(request)
        return RemoteTaskCreateResponse(result: .rejected(reason: .busy, message: nil))
    }

    func recordedConversationFlagRequests() -> [RemoteConversationFlagRequest] { conversationFlagRequests }
    func recordedConversationCloseRequests() -> [RemoteConversationCloseRequest] { conversationCloseRequests }
    func recordedQueueUpdateRequests() -> [RemoteConversationQueueUpdateRequest] { queueUpdateRequests }
    func recordedInterruptRequests() -> [RemoteConversationInterruptRequest] { interruptRequests }
    func recordedLocalDraftReleaseRequests() -> [RemoteConversationLocalDraftReleaseRequest] {
        localDraftReleaseRequests
    }
    func recordedSessionStartRequests() -> [RemoteSessionStartRequest] { sessionStartRequests }
    func recordedTaskCreateRequests() -> [RemoteTaskCreateRequest] { taskCreateRequests }
    func recordedWorkspaceDoneRequests() -> [RemoteWorkspaceDoneRequest] { workspaceDoneRequests }
    func helloCallCount() -> Int { helloCalls }
    func recordedEventCursors() -> [ConversationEventCursor?] { eventCursors }
    func recordedEventRequests() -> [RemoteGatewayEventsRequest] { eventRequests }
    func waitForEventsCallCount(_ count: Int) async throws { try await eventCalls.wait(for: count) }
    func recordedSendRequests() -> [RemoteMessageSendRequest] { sendRequests }
    func recordedQuestionAnswers() -> [RemoteQuestionAnswerRequest] { questionAnswerRequests }
    func recordedReadAcknowledgements() -> [RemoteConversationReadAcknowledgementRequest] {
        readAcknowledgements
    }
    func waitForSendCallCount(_ count: Int) async throws { try await sendCalls.wait(for: count) }

    private func execute<Value>(_ script: ScriptedCall<Value>) async throws -> Value {
        if let gate = script.gate {
            try await gate.wait()
        }
        return try script.result.get()
    }
}

private actor ScriptedEventStream: EventStreamClientProtocol {
    private let operations: OperationLog
    private var connections: [Result<ScriptedSubscription, GatewayFailure>]

    init(
        operations: OperationLog,
        connections: [Result<ScriptedSubscription, GatewayFailure>]
    ) {
        self.operations = operations
        self.connections = connections
    }

    func connect() async throws -> any EventStreamSubscriptionProtocol {
        await operations.append("connect")
        return try connections.removeFirst().get()
    }
}

private actor ScriptedSubscription: EventStreamSubscriptionProtocol {
    private var queued: [Result<CompatibleGatewayStreamMessage, GatewayFailure>] = []
    private var waiters: [CheckedContinuation<CompatibleGatewayStreamMessage, any Error>] = []
    private var closed = false
    private let receiveCalls = CallCounter()
    private let closeCalls = CallCounter()
    private let closeFailure: GatewayFailure?
    private let closeGate: CancellationAwareGate?
    private let pingGate: CancellationAwareGate?
    private let pingFailure: (any Error)?
    private let pingCalls = CallCounter()
    private var pings = 0

    init(
        closeFailure: GatewayFailure? = nil,
        closeGate: CancellationAwareGate? = nil,
        pingGate: CancellationAwareGate? = nil,
        pingFailure: (any Error)? = nil
    ) {
        self.closeFailure = closeFailure
        self.closeGate = closeGate
        self.pingGate = pingGate
        self.pingFailure = pingFailure
    }

    func ping() async throws {
        pings += 1
        await pingCalls.increment()
        if let pingGate { try await pingGate.wait() }
        try Task.checkCancellation()
        guard !closed else { throw GatewayFailure.network(reason: .connectionLost) }
        if let pingFailure { throw pingFailure }
    }

    func pingCount() -> Int { pings }
    func waitForPingCount(_ count: Int) async throws { try await pingCalls.wait(for: count) }

    func nextMessage() async throws -> CompatibleGatewayStreamMessage {
        await receiveCalls.increment()
        if closed {
            if let closeFailure { throw closeFailure }
            throw CancellationError()
        }
        if queued.isEmpty == false { return try queued.removeFirst().get() }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func close() async {
        await closeCalls.increment()
        if let closeGate {
            try? await closeGate.wait()
        }
        guard closed == false else { return }
        closed = true
        let activeWaiters = waiters
        waiters.removeAll()
        if let closeFailure {
            activeWaiters.forEach { $0.resume(throwing: closeFailure) }
        } else {
            activeWaiters.forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    func send(_ message: CompatibleGatewayStreamMessage) {
        guard closed == false else { return }
        if waiters.isEmpty {
            queued.append(.success(message))
        } else {
            waiters.removeFirst().resume(returning: message)
        }
    }

    func waitForReceiveCount(_ count: Int) async throws { try await receiveCalls.wait(for: count) }
    func waitForCloseCount(_ count: Int) async throws { try await closeCalls.wait(for: count) }
    func isClosed() -> Bool { closed }
}

private actor ControlledSleeper: ConnectionSleeping {
    private var durations: [Duration] = []
    private var pendingAdvances = 0
    private var waiterOrder: [UUID] = []
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private let requests = CallCounter()

    func sleep(for duration: Duration) async throws {
        durations.append(duration)
        await requests.increment()
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if pendingAdvances > 0 {
                    pendingAdvances -= 1
                    continuation.resume()
                } else {
                    waiterOrder.append(id)
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func advance() {
        while waiterOrder.isEmpty == false {
            let id = waiterOrder.removeFirst()
            if let continuation = waiters.removeValue(forKey: id) {
                continuation.resume()
                return
            }
        }
        // A test can advance after observing the request counter but before
        // sleep resumes from that actor hop and installs its continuation.
        pendingAdvances += 1
    }

    func waitForRequestCount(_ count: Int) async throws { try await requests.wait(for: count) }
    func requestedDurations() -> [Duration] { durations }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

private struct FixedJitter: ConnectionJitterProviding {
    let value: Double
    func sample() async -> Double { value }
}

private struct FixedRequestIDFactory: SendRequestIDFactory {
    let value: String
    func makeRequestID() -> String { value }
}

private final class SequencedRequestIDFactory: SendRequestIDFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String]

    init(values: [String]) {
        self.values = values
    }

    func makeRequestID() -> String {
        lock.lock()
        defer { lock.unlock() }
        return values.isEmpty ? "fallback-id" : values.removeFirst()
    }
}

private actor ControlledSendDispatchWaiter: SendDispatchWaiting {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let arrivals = CallCounter()

    func waitBeforeDispatch() async {
        await arrivals.increment()
        guard isOpen == false else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitForWaiterCount(_ count: Int) async throws {
        try await arrivals.wait(for: count)
    }

    func open() {
        guard isOpen == false else { return }
        isOpen = true
        let activeWaiters = waiters
        waiters.removeAll()
        activeWaiters.forEach { $0.resume() }
    }
}

private actor OperationLog {
    private var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
    func values() -> [String] { entries }
}

private actor CallCounter {
    private var count = 0
    private var waiters: [UUID: (target: Int, continuation: CheckedContinuation<Void, any Error>)] = [:]

    func increment() {
        count += 1
        let readyIDs = waiters.compactMap { id, waiter in
            count >= waiter.target ? id : nil
        }
        for id in readyIDs {
            waiters.removeValue(forKey: id)?.continuation.resume()
        }
    }

    func wait(for target: Int) async throws {
        guard count < target else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if count >= target {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = (target, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}

private actor CancellationAwareGate {
    private let ignoresCancellation: Bool
    private let entries = CallCounter()
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    init(ignoresCancellation: Bool = false) {
        self.ignoresCancellation = ignoresCancellation
    }

    func waitForEntry() async throws { try await entries.wait(for: 1) }

    func wait() async throws {
        await entries.increment()
        let id = UUID()
        if ignoresCancellation {
            try await withCheckedThrowingContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
            return
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func open() {
        guard isOpen == false else { return }
        isOpen = true
        let activeWaiters = waiters.values
        waiters.removeAll()
        activeWaiters.forEach { $0.resume() }
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

private enum TestFailure: Error {
    case streamFinished
    case timedOut
}

private final class LifecycleTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now

    func now() -> ContinuousClock.Instant { lock.withLock { instant } }
    func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}
