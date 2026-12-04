#if DEBUG
import Foundation
import RemoteProtocol
import ToasttyMobileDomain
import UIKit

/// Gives the normal launch, session and transcript code a repeatable Mac for
/// process-level tests. The first visit populates the real preview store.
struct ToasttyCoordinatorReopenFixture: Equatable, Sendable {
    enum Mode: String, Sendable {
        case seed
        case waiting
        case disconnected
        case returnsOnForeground = "returns-on-foreground"
        case rebuiltOnForeground = "rebuilt-on-foreground"
    }

    let mode: Mode
    let pairingID: UUID
    private let hasWaitingDraft: Bool

    init?(environment: [String: String]) {
        guard let mode = environment["TOASTTY_MOBILE_REOPEN_FIXTURE"].flatMap(Mode.init(rawValue:)),
              let pairingID = environment["TOASTTY_MOBILE_REOPEN_FIXTURE_PAIRING"].flatMap(UUID.init(uuidString:))
        else { return nil }
        self.mode = mode
        self.pairingID = pairingID
        hasWaitingDraft = environment["TOASTTY_MOBILE_REOPEN_FIXTURE_SHARED_DRAFT"] == "1"
    }

    private var scope: String { "com.giantthings.toastty.mobile.reopen-fixture.\(pairingID.uuidString)" }

    var sharedDraftStore: ToasttySharedDraftStore {
        ToasttySharedDraftStore(directory: URL.cachesDirectory.appending(
            path: "\(scope).shared-drafts", directoryHint: .isDirectory
        ))
    }

    @MainActor
    func makeSessionController(runtimeMode: ToasttyMobileRuntimeMode) -> AppSessionController {
        let directory = URL.cachesDirectory.appending(path: scope, directoryHint: .isDirectory)
        let defaults = UserDefaults(suiteName: scope)!
        let store = KeychainMobileCredentialStore(service: scope)
        if mode == .seed {
            let credential = try! StoredMobileCredential(
                gatewayURL: URL(string: "https://studio-mac.reopen-fixture.ts.net")!,
                device: RemoteGatewayDeviceSummary(id: pairingID, name: "Fixture iPhone", scopes: [.read, .send]),
                credentialCreatedAt: Date(timeIntervalSince1970: 1_786_406_400),
                bearerToken: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
            )
            try! store.save(credential)
        }
        if hasWaitingDraft { ToasttySharedDraftFixture.seed(sharedDraftStore, handoff: .waiting) }
        let preview = CoordinatorPreviewCache(
            directory: directory, defaults: defaults, securityClient: SystemMobileCredentialSecurityClient(),
            tokenAccount: pairingID.uuidString
        )
        let activation = ReopenFixtureActivation()
        let mac = ReopenFixtureMac(mode: mode, activation: activation)
        return AppSessionController(
            runtimeMode: runtimeMode,
            credentialVault: ReopenFixtureVault(backing: MobileCredentialVault(store: store)),
            pairingClient: FixturePairingClient(behavior: .success),
            scanner: FixturePairingScanner(),
            deviceName: { "Fixture iPhone" },
            initialSnapshot: MobileHomeSnapshot(hostName: "Studio Mac", workspaces: []),
            initialConnectionState: .offline,
            coordinatorPreview: preview,
            liveSessionsFactory: { credential, _, home, onTerminal, onFreshness in
                let coordinator = ConnectionCoordinator(gateway: mac, eventStream: mac, deviceScopes: credential.device.scopes)
                return LiveSessionsController(
                    coordinator: coordinator, hostName: "Studio Mac", homeController: home,
                    onTerminal: onTerminal, onFreshness: onFreshness
                )
            }
        )
    }
}

/// Restore and remove the fixture pairing through the real vault. Keep device
/// refresh, revoke and media requests off the network in the fixture process.
private struct ReopenFixtureVault: AppSessionCredentialVault {
    enum Failure: Error { case transportIsSimulated }

    let backing: MobileCredentialVault

    func restore() async -> MobileCredentialLoadResult { await backing.restore() }
    func currentCredential() async -> StoredMobileCredential? { await backing.currentCredential() }
    func currentGeneration() async -> MobileCredentialGeneration { await backing.currentGeneration() }
    func delete() async throws { try await backing.delete() }

    func credential() async throws -> GatewayCredential? { throw Failure.transportIsSimulated }

    func install(_ credential: StoredMobileCredential) async throws -> MobileCredentialGeneration {
        try await backing.install(credential)
    }

    func delete(ifCurrent generation: MobileCredentialGeneration) async throws -> Bool {
        try await backing.delete(ifCurrent: generation)
    }
}

@MainActor
private final class ReopenFixtureActivation: NSObject {
    private var didBackground = false
    private(set) var didReturn = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(enteredForeground), name: UIApplication.willEnterForegroundNotification, object: nil
        )
    }

    @objc private func enteredBackground() { didBackground = true }
    @objc private func enteredForeground() { didReturn = didBackground }
}

private struct ReopenFixtureMac: GatewayClientProtocol, EventStreamClientProtocol {
    // The static screen fixture intercepts its own conversation ID in Debug.
    // A distinct identity takes the same live transcript path as a real Mac.
    private static let coordinatorID = RemoteConversationID(rawValue: UUID(uuidString: "B2000000-0000-0000-0000-000000000090")!)
    private static let coordinatorWorkspaceID = ToasttyMobileFixture.coordinatorWorkspaceID
    private static let projectWorkspaceID = ToasttyMobileFixture.previewWorkspaceID
    private static let projectID = RemoteConversationID(rawValue: UUID(uuidString: "B1000000-0000-0000-0000-000000000001")!)
    private static let runID = RemoteProjectionRunID(rawValue: UUID(uuidString: "D2000000-0000-0000-0000-000000000001")!)
    private static let epoch = RemoteInputEpoch(bindingID: UUID(uuidString: "D1000000-0000-0000-0000-000000000099")!, counter: 1)
    private static let timestamp = Date(timeIntervalSince1970: 1_786_406_400)

    private static let traceTaskID = UUID(uuidString: "B1000000-0000-0000-0000-000000000080")!
    private static let traceTaskWorkspaceID = UUID(uuidString: "B1000000-0000-0000-0000-000000000081")!
    private var tracesNavigation: Bool {
        ProcessInfo.processInfo.environment["TOASTTY_MOBILE_NAVIGATION_TRACE"] == "1"
    }

    let mode: ToasttyCoordinatorReopenFixture.Mode
    let activation: ReopenFixtureActivation

    func hello() async throws -> RemoteGatewayHelloResponse {
        switch mode {
        case .seed:
            break
        case .waiting:
            // The test ends this process while its first request is in flight.
            try await Task.sleep(for: .seconds(60))
            throw GatewayFailure.network(reason: .timedOut)
        case .disconnected:
            throw GatewayFailure.network(reason: .offline)
        case .returnsOnForeground, .rebuiltOnForeground:
            while await activation.didReturn == false {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        var hello = RemoteGatewayHelloResponse()
        hello.capabilities += [.coordinatorChatRead, .taskCreate]
        if tracesNavigation { hello.capabilities += [.conversationBackwardPaging] }
        return hello
    }

    func sessions() async throws -> CompatibleSessionListSnapshot { snapshot }

    func connect() async throws -> any EventStreamSubscriptionProtocol {
        if tracesNavigation { NSLog("CHAT-REOPEN host stream connected") }
        return ReopenFixtureSubscription(snapshot: snapshot)
    }

    func pair(_ request: RemoteGatewayPairRequest) async throws -> RemoteGatewayPairResponse {
        throw GatewayFailure.invalidResponse
    }

    func send(_ request: RemoteMessageSendRequest) async throws -> RemoteMessageSendResult {
        throw GatewayFailure.invalidResponse
    }

    func taskCreateOptions(_ request: RemoteTaskCreateOptionsRequest) async throws -> RemoteTaskCreateOptionsResponse {
        ToasttyMobileFixture.taskCreateOptions(workspaces: snapshot.presentation().topLevelWorkspaces.filter { !$0.isCoordinator })
    }

    func readCoordinatorChat(_ request: RemoteCoordinatorChatReadRequest) async throws -> RemoteCoordinatorChatReadResponse {
        RemoteCoordinatorChatReadResponse(result: .moved)
    }

    func acknowledgeConversationRead(
        _ request: RemoteConversationReadAcknowledgementRequest
    ) async throws -> RemoteConversationReadAcknowledgementResponse {
        RemoteConversationReadAcknowledgementResponse(result: .acknowledged)
    }

    func events(
        conversationID: RemoteConversationID,
        cursor: ConversationEventCursor?,
        limit: Int?
    ) async throws -> CompatibleGatewayEventsResponse {
        guard let source = events(for: conversationID) else { return .conversationNotFound }
        if tracesNavigation {
            NSLog("CHAT-REOPEN events forward id=%@ after=%@", conversationID.rawValue.uuidString,
                  cursor.map { String($0.afterSequence) } ?? "nil")
            if let cursor, let last = source.last {
                // Keep the refresh pending while the test inspects the
                // retained view. Add one reply for each return.
                try await Task.sleep(for: .seconds(5))
                let sequence = cursor.afterSequence + 1
                let reply = CompatibleConversationEvent.known(ConversationEvent(
                    conversationID: conversationID, sequence: sequence,
                    eventID: "new-reply-\(sequence)", timestamp: Self.timestamp.addingTimeInterval(TimeInterval(sequence * 60)),
                    provider: .claude, payload: .assistantMessage(.init(
                        text: "New reply \(sequence) while you were away.", phase: .final
                    ))
                ))
                return page(conversationID: conversationID, source: [source[0], reply],
                            events: sequence > last.sequence ? [reply] : [])
            }
        }
        let events = source.filter { $0.sequence > (cursor?.afterSequence ?? 0) }
        return page(conversationID: conversationID, source: source, events: Array(events.prefix(limit ?? events.count)))
    }

    func events(_ request: RemoteGatewayEventsRequest) async throws -> CompatibleGatewayEventsResponse {
        guard let backward = request.backward else {
            return try await events(conversationID: request.conversationID, cursor: request.cursor, limit: request.limit)
        }
        guard let source = events(for: request.conversationID) else { return .conversationNotFound }
        if tracesNavigation {
            NSLog("CHAT-REOPEN events backward id=%@ request=%@", request.conversationID.rawValue.uuidString,
                  String(describing: backward))
        }
        let events: [CompatibleConversationEvent] = switch backward {
        case .latest: source
        case .before(let cursor): source.filter { $0.sequence < cursor.beforeSequence }
        }
        return page(
            conversationID: request.conversationID, source: source, events: Array(events.suffix(request.limit ?? events.count))
        )
    }

    private func page(
        conversationID: RemoteConversationID, source: [CompatibleConversationEvent], events: [CompatibleConversationEvent]
    ) -> CompatibleGatewayEventsResponse {
        .page(CompatibleConversationEventPage(
            conversationID: conversationID, projectionRunID: Self.runID,
            projectionGeneration: projectionGeneration(for: conversationID),
            events: events, latestSequence: source.last?.sequence ?? 0, firstAvailableSequence: source.first?.sequence,
            historyTruncated: false
        ))
    }

    private var snapshot: CompatibleSessionListSnapshot {
        CompatibleSessionListSnapshot(
            projectionRunID: Self.runID,
            conversations: [
                summary(Self.coordinatorID, workspaceID: Self.coordinatorWorkspaceID, workspaceTitle: "Coordinator", title: "Toasty"),
                summary(Self.projectID, workspaceID: tracesNavigation ? Self.traceTaskWorkspaceID : Self.projectWorkspaceID,
                        workspaceTitle: "toastty", title: "Release checks"),
            ],
            workspaces: [
                RemoteWorkspaceSummary(
                    id: Self.coordinatorWorkspaceID, title: "Coordinator", panels: [],
                    isCoordinator: true, coordinatorConversationID: Self.coordinatorID
                ),
                RemoteWorkspaceSummary(id: Self.projectWorkspaceID, title: "toastty", panels: []),
            ] + (tracesNavigation ? [RemoteWorkspaceSummary(
                id: Self.traceTaskWorkspaceID, title: "Release checks", panels: [],
                parentWorkspaceID: Self.projectWorkspaceID
            )] : []),
            generatedAt: Self.timestamp,
            tasks: tracesNavigation ? RemoteTaskBoard(
                tasks: [RemoteTaskSummary(
                    id: Self.traceTaskID, title: "Release checks", group: .idle,
                    statusLine: "Idle", stageTitle: "Idle", stageReason: "Fixture",
                    projectWorkspaceID: Self.projectWorkspaceID, projectTitle: "toastty",
                    taskSpaceWorkspaceID: Self.traceTaskWorkspaceID, activityAt: Self.timestamp
                )],
                idle: [RemoteTaskBoardEntry(taskID: Self.traceTaskID)]
            ) : RemoteTaskBoard()
        )
    }

    private func summary(
        _ conversationID: RemoteConversationID, workspaceID: UUID, workspaceTitle: String, title: String
    ) -> CompatibleConversationSummary {
        CompatibleConversationSummary(
            conversationID: conversationID, provider: .claude, title: title,
            placement: RemoteConversationPlacement(workspaceID: workspaceID, workspaceTitle: workspaceTitle),
            cwd: nil, state: .ready, presentationStatus: .known(.ready), inputAvailability: .openPrompt(epoch: Self.epoch),
            projectionGeneration: projectionGeneration(for: conversationID),
            latestSequence: events(for: conversationID)?.last?.sequence ?? 0,
            updatedAt: Self.timestamp
        )
    }

    private func projectionGeneration(for conversationID: RemoteConversationID) -> UInt64 {
        mode == .rebuiltOnForeground && conversationID == Self.coordinatorID ? 2 : 1
    }

    private func events(for conversationID: RemoteConversationID) -> [CompatibleConversationEvent]? {
        var payloads: [ConversationEventPayload] = []
        switch conversationID {
        case Self.coordinatorID where mode == .rebuiltOnForeground:
            payloads = [.assistantMessage(.init(text: "The Mac rebuilt this conversation.", phase: .final))]
        case Self.coordinatorID:
            for check in 1...10 {
                payloads.append(.userMessage(.init(text: "Could you check release step \(check)?", origin: .remote)))
                payloads.append(.assistantMessage(.init(
                    text: "Release step \(check) is complete. The results are ready for review.", phase: .final
                )))
            }
            payloads.append(.userMessage(.init(text: "Did the Mac tests finish?", origin: .remote)))
            payloads.append(.assistantMessage(.init(
                text: "The Mac suite passed. The iPhone check is still running.", phase: .final
            )))
            if tracesNavigation {
                payloads.append(.assistantMessage(.init(
                    text: "Open [Release checks](toastty://task/\(Self.traceTaskID.uuidString)).", phase: .final
                )))
            }
            if mode == .returnsOnForeground {
                payloads.append(.assistantMessage(.init(text: "The iPhone check passed too.", phase: .final)))
            }
        case Self.projectID:
            if tracesNavigation {
                for step in 1...24 {
                    payloads.append(.assistantMessage(.init(
                        text: "Checklist item \(step) is ready for review. The fixture keeps the same history every time.", phase: .final
                    )))
                }
            } else {
                payloads.append(.assistantMessage(.init(text: "The release checklist is ready.", phase: .final)))
            }
        default:
            return nil
        }
        return payloads.enumerated().map { index, payload in
            .known(ConversationEvent(
                conversationID: conversationID, sequence: UInt64(index + 1), eventID: "fixture-message-\(index + 1)",
                timestamp: Self.timestamp.addingTimeInterval(TimeInterval(index * 60)), provider: .claude, payload: payload
            ))
        }
    }
}

private actor ReopenFixtureSubscription: EventStreamSubscriptionProtocol {
    private var nextSnapshot: CompatibleSessionListSnapshot?
    private var isClosed = false
    private var receiver: CheckedContinuation<CompatibleGatewayStreamMessage, any Error>?

    init(snapshot: CompatibleSessionListSnapshot) { nextSnapshot = snapshot }

    func nextMessage() async throws -> CompatibleGatewayStreamMessage {
        guard !isClosed else { throw CancellationError() }
        if let snapshot = nextSnapshot {
            nextSnapshot = nil
            return .sessionList(snapshot)
        }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func ping() async throws {
        if isClosed { throw CancellationError() }
    }

    func close() async {
        isClosed = true
        receiver?.resume(throwing: CancellationError())
        receiver = nil
    }
}
#endif
