import AppKit
import Combine
import CoreState
import Foundation
import RemoteProtocol

/// Facade handed to the gateway request handler. The gateway server is
/// main-actor bound, so every call arrives on the main actor; this bridge
/// makes that contract explicit and forwards into the service's isolated
/// state. `assumeIsolated` traps loudly if a future transport ever calls the
/// facade off the main actor.
final class RemoteAccessFacadeBridge: RemoteSessionFacade, @unchecked Sendable {
    weak var service: RemoteAccessService?

    func sessionList(at date: Date) -> RemoteSessionListSnapshot {
        MainActor.assumeIsolated {
            service?.facadeSessionList(at: date)
                ?? RemoteSessionListSnapshot(
                    projectionRunID: RemoteProjectionRunID(),
                    conversations: [],
                    generatedAt: date
                )
        }
    }

    func conversationSnapshot(for conversationID: RemoteConversationID, at date: Date) -> RemoteConversationSnapshot? {
        MainActor.assumeIsolated {
            service?.facadeConversationSnapshot(for: conversationID, at: date)
        }
    }

    func conversationEvents(
        for conversationID: RemoteConversationID,
        after cursor: ConversationEventCursor?,
        limit: Int
    ) -> ConversationEventPageOutcome {
        MainActor.assumeIsolated {
            service?.facadeConversationEvents(for: conversationID, after: cursor, limit: limit)
                ?? .conversationNotFound
        }
    }

    func conversationEvents(
        for conversationID: RemoteConversationID,
        before cursor: ConversationEventBackwardCursor?,
        limit: Int
    ) -> ConversationEventPageOutcome {
        MainActor.assumeIsolated {
            service?.facadeConversationEvents(for: conversationID, before: cursor, limit: limit)
                ?? .conversationNotFound
        }
    }
}

/// Bridges the gateway's synchronous main-actor send call into the service.
final class RemoteAccessQuestionAnswerBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?
    func answer(_ request: RemoteQuestionAnswerRequest, device: RemoteDeviceRecord) -> RemoteQuestionAnswerResult {
        MainActor.assumeIsolated {
            service?.performQuestionAnswer(request, device: device) ?? .rejected(reason: .notBound)
        }
    }
}

final class RemoteAccessSendBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func send(_ request: RemoteMessageSendRequest, device: RemoteDeviceRecord) -> RemoteMessageSendResult {
        MainActor.assumeIsolated {
            service?.performRemoteSend(request, device: device) ?? .rejected(reason: .notBound)
        }
    }
}

/// Bridges the gateway's authenticated read acknowledgement into the
/// main-actor-owned conversation and workspace state.
final class RemoteAccessReadAcknowledgementBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func acknowledge(
        _ request: RemoteConversationReadAcknowledgementRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationReadAcknowledgementResult {
        MainActor.assumeIsolated {
            service?.acknowledgeConversationRead(request, device: device) ?? .conversationNotFound
        }
    }
}

/// Bridges a device's read of the coordinator's chat into the main-actor-owned
/// read point.
final class RemoteAccessCoordinatorChatReadBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func read(
        _ request: RemoteCoordinatorChatReadRequest,
        device: RemoteDeviceRecord
    ) -> RemoteCoordinatorChatReadResult {
        MainActor.assumeIsolated {
            service?.readCoordinatorChat(request, device: device) ?? .noCoordinator
        }
    }
}

/// Bridges the gateway's check of an attached image's message into the
/// main-actor-owned conversation projection.
final class RemoteAccessCoordinatorConversationEventsBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func events(_ conversationID: RemoteConversationID) -> [ConversationEvent]? {
        MainActor.assumeIsolated {
            service?.coordinatorConversationEvents(conversationID)
        }
    }
}

/// Bridges the gateway's read of the coordinator's quiet digests into the
/// main-actor-owned coordinator.
final class RemoteAccessCoordinatorQuietDigestsBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func digests() -> RemoteCoordinatorQuietDigests {
        MainActor.assumeIsolated {
            service?.coordinatorQuietDigests() ?? RemoteCoordinatorQuietDigests(keys: [])
        }
    }
}

/// Bridges the gateway's read of the coordinator's own queue into the
/// main-actor-owned coordinator.
final class RemoteAccessCoordinatorQueueBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func queue() -> RemoteCoordinatorQueue {
        MainActor.assumeIsolated {
            service?.coordinatorQueue() ?? RemoteCoordinatorQueueProjection.queue(
                held: [], waiting: [], conversationID: nil, heldSetToken: nil
            )
        }
    }

    /// The folders of the uploads that the coordinator's waiting messages
    /// name, for the attachment store's sweep.
    @MainActor
    func namedUploads() -> Set<String> {
        service?.uploadsNamedByCoordinatorMessages() ?? []
    }
}

/// Bridges the gateway's read of the finished tasks into the main-actor-owned
/// task board.
final class RemoteAccessFinishedTasksBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func finishedTasks() -> RemoteFinishedTasks {
        MainActor.assumeIsolated {
            service?.currentFinishedTasks() ?? RemoteFinishedTasks(tasks: [])
        }
    }
}

/// Bridges the gateway's read of the coordinator's messages with cards into
/// the main-actor-owned conversation projection.
final class RemoteAccessCoordinatorCardMessagesBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func messages() -> RemoteCoordinatorCardMessages? {
        MainActor.assumeIsolated { service?.currentCoordinatorCardMessages() }
    }
}

/// Bridges the gateway's authenticated done request into the main-actor-owned
/// workspace state.
final class RemoteAccessWorkspaceDoneBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func setDone(
        _ request: RemoteWorkspaceDoneRequest,
        device: RemoteDeviceRecord
    ) -> RemoteWorkspaceDoneResult {
        MainActor.assumeIsolated {
            service?.setWorkspaceDone(request, device: device) ?? .workspaceNotFound
        }
    }
}

/// Bridges the gateway's authenticated flag request into the main-actor-owned
/// session registry.
final class RemoteAccessConversationFlagBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func setFlag(
        _ request: RemoteConversationFlagRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationFlagResult {
        MainActor.assumeIsolated {
            service?.setConversationFlag(request, device: device) ?? .conversationNotFound
        }
    }
}

/// Bridges the gateway's authenticated close request into the main-actor-owned
/// workspace layout.
final class RemoteAccessConversationCloseBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func close(
        _ request: RemoteConversationCloseRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationCloseResult {
        MainActor.assumeIsolated {
            service?.closeConversation(request, device: device) ?? .conversationNotFound
        }
    }
}

/// Bridges the gateway's authenticated queue edit into the main-actor-owned
/// send queue.
final class RemoteAccessQueueUpdateBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func update(
        _ request: RemoteConversationQueueUpdateRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationQueueUpdateResult {
        MainActor.assumeIsolated {
            service?.performQueueUpdate(request, device: device) ?? .conversationNotFound
        }
    }
}

/// Bridges the gateway's authenticated interrupt into the main-actor-owned
/// terminal delivery path.
final class RemoteAccessInterruptBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func interrupt(
        _ request: RemoteConversationInterruptRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationInterruptResult {
        MainActor.assumeIsolated {
            service?.performRemoteInterrupt(request, device: device) ?? .rejected(reason: .notBound)
        }
    }
}

/// Bridges the gateway's authenticated draft release into the main-actor-owned
/// input coordinator.
final class RemoteAccessLocalDraftReleaseBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func release(
        _ request: RemoteConversationLocalDraftReleaseRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationLocalDraftReleaseResult {
        MainActor.assumeIsolated {
            service?.performLocalDraftRelease(request, device: device) ?? .rejected(reason: .notBound)
        }
    }
}

/// Bridges the gateway's synchronous options request into the main-actor
/// session starter.
final class RemoteAccessSessionStartBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func options(
        _ request: RemoteSessionStartOptionsRequest,
        device: RemoteDeviceRecord
    ) -> RemoteSessionStartOptionsResponse {
        MainActor.assumeIsolated {
            service?.sessionStartOptions(request, device: device)
                ?? RemoteSessionStartOptionsResponse(
                    permission: RemoteGatewayRequestHandler.sessionStartPermission(for: device),
                    workspace: .notFound
                )
        }
    }
}

final class RemoteAccessTaskCreateBridge: @unchecked Sendable {
    weak var service: RemoteAccessService?

    func options(
        _ request: RemoteTaskCreateOptionsRequest,
        device: RemoteDeviceRecord
    ) -> RemoteTaskCreateOptionsResponse {
        MainActor.assumeIsolated {
            service?.taskCreateOptions(request, device: device)
                ?? RemoteTaskCreateOptionsResponse(
                    permission: RemoteGatewayRequestHandler.sessionStartPermission(for: device)
                )
        }
    }
}

enum RemoteAccessPreferences {
    /// The local port of the user's own Toastty, which uses the real home.
    static let defaultPort: UInt16 = 42871
    /// Local ports for runtime-isolated instances: dev, worktree, and test
    /// runs. They never use `defaultPort`, so they cannot take the user's
    /// Toastty's port or the Tailscale Serve mapping that points at it.
    static let isolatedPortRange: ClosedRange<UInt16> = 42872...43871
    private static let enabledKey = "toastty.remoteAccess.enabled"
    private static let portKey = "toastty.remoteAccess.port"
    private static let tailnetOriginKey = "toastty.remoteAccess.tailnetOrigin"

    static func loadEnabled(userDefaults: UserDefaults = ToasttyAppDefaults.current) -> Bool {
        userDefaults.bool(forKey: enabledKey)
    }

    static func persistEnabled(_ enabled: Bool, userDefaults: UserDefaults = ToasttyAppDefaults.current) {
        userDefaults.set(enabled, forKey: enabledKey)
    }

    /// A saved or launch-argument `toastty.remoteAccess.port` wins. Without
    /// one, the port belongs to the instance: see `instancePort`.
    static func loadPort(
        userDefaults: UserDefaults = ToasttyAppDefaults.current,
        runtimePaths: ToasttyRuntimePaths
    ) -> UInt16 {
        let stored = userDefaults.integer(forKey: portKey)
        guard stored > 0, stored <= UInt16.max, stored >= 1024 else {
            return instancePort(runtimePaths: runtimePaths)
        }
        return UInt16(stored)
    }

    /// The user's Toastty uses `defaultPort`. A runtime-isolated instance
    /// gets a port in `isolatedPortRange` from its runtime home path, so the
    /// port is the same at every launch, and several instances can run
    /// Remote Access at once. Two instances can still get the same port;
    /// the second one then reports that the port is in use.
    static func instancePort(runtimePaths: ToasttyRuntimePaths) -> UInt16 {
        guard let runtimeHomeURL = runtimePaths.runtimeHomeURL else { return defaultPort }
        let hash = ToasttyRuntimePaths.stableHash(for: runtimeHomeURL.path)
        let offset = hash % UInt64(isolatedPortRange.count)
        return isolatedPortRange.lowerBound + UInt16(offset)
    }

    static func loadTailnetOrigin(userDefaults: UserDefaults = ToasttyAppDefaults.current) -> String? {
        let value = userDefaults.string(forKey: tailnetOriginKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, value.isEmpty == false else { return nil }
        return value
    }

    static func persistTailnetOrigin(_ origin: String?, userDefaults: UserDefaults = ToasttyAppDefaults.current) {
        let trimmed = origin?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, trimmed.isEmpty == false {
            userDefaults.set(trimmed, forKey: tailnetOriginKey)
        } else {
            userDefaults.removeObject(forKey: tailnetOriginKey)
        }
    }

    // Earlier builds persisted a per-conversation allowlist. Remote replies
    // now default on, so retaining or inverting those values would give stale
    // conversation IDs unintended meaning.
    private static let legacyWriteEnabledConversationsKey = "toastty.remoteAccess.writeEnabledConversations"

    static func discardLegacyWriteEnabledConversations(userDefaults: UserDefaults = ToasttyAppDefaults.current) {
        userDefaults.removeObject(forKey: legacyWriteEnabledConversationsKey)
    }
}

/// Default-on, process-local overrides for active conversations. Device scope
/// remains the durable remote-send kill switch.
struct RemoteSessionWritePolicy: Equatable, Sendable {
    private(set) var disabledConversationIDs: Set<RemoteConversationID> = []

    func isEnabled(for conversationID: RemoteConversationID) -> Bool {
        disabledConversationIDs.contains(conversationID) == false
    }

    /// Overlays the host's write policy without weakening provider-derived
    /// availability. Disabled sessions remain explicitly read-only even if
    /// their provider has an open prompt.
    func inputAvailability(
        providerAvailability: RemoteInputAvailability,
        for conversationID: RemoteConversationID
    ) -> RemoteInputAvailability {
        isEnabled(for: conversationID)
            ? providerAvailability
            : .unavailable(reason: .sessionWritesDisabled)
    }

    @discardableResult
    mutating func setEnabled(_ enabled: Bool, for conversationID: RemoteConversationID) -> Bool {
        if enabled {
            return disabledConversationIDs.remove(conversationID) != nil
        }
        return disabledConversationIDs.insert(conversationID).inserted
    }
}

/// Process-local enrichment that correlates an accepted remote send with the
/// next matching provider transcript user message. This must be expired when
/// a transcript file is replaced: the replacement tailer replays history from
/// byte zero, and historical same-text input cannot confirm a new send.
struct RemotePendingSendCorrelator: Sendable {
    private struct PendingSend: Sendable {
        var clientRequestID: String
        var trimmedText: String
        var displayText: String?
        var deliveryMode: RemoteMessageDeliveryMode
        var earliestEchoAt: Date
        /// Reported unconfirmed after its deadline. It may still be the next
        /// user message: a provider can hold a delivery in its prompt until
        /// someone submits it on the Mac.
        var isExpired = false
    }

    private var pendingSendsByConversationID: [RemoteConversationID: [PendingSend]] = [:]

    var conversationIDs: Set<RemoteConversationID> {
        Set(pendingSendsByConversationID.keys)
    }

    mutating func record(
        _ request: RemoteMessageSendRequest,
        deliveredText: String? = nil,
        deliveryMode: RemoteMessageDeliveryMode = .prompt,
        earliestEchoAt: Date = .distantPast
    ) {
        let pendingSend = PendingSend(
            clientRequestID: request.clientRequestID,
            trimmedText: (deliveredText ?? request.text).trimmingCharacters(in: .whitespacesAndNewlines),
            displayText: request.attachments.isEmpty ? nil : request.displayText,
            deliveryMode: deliveryMode,
            earliestEchoAt: earliestEchoAt
        )
        var pendingSends = pendingSendsByConversationID[request.conversationID, default: []]
        pendingSends.append(pendingSend)
        // Bound the pending list; a confirmation that never arrives must not
        // leak memory.
        if pendingSends.count > 32 {
            pendingSends.removeFirst()
        }
        pendingSendsByConversationID[request.conversationID] = pendingSends
    }

    func contains(clientRequestID: String, for conversationID: RemoteConversationID) -> Bool {
        pendingSendsByConversationID[conversationID]?.contains { $0.clientRequestID == clientRequestID } == true
    }

    mutating func discard(for conversationID: RemoteConversationID) {
        pendingSendsByConversationID.removeValue(forKey: conversationID)
    }

    mutating func discard(clientRequestID: String, for conversationID: RemoteConversationID) {
        guard var pending = pendingSendsByConversationID[conversationID] else { return }
        pending.removeAll { $0.clientRequestID == clientRequestID }
        store(pending, for: conversationID)
    }

    /// Keeps a send whose deadline passed matchable by the next user message
    /// only. See `stamp`.
    mutating func expire(clientRequestID: String, for conversationID: RemoteConversationID) {
        guard var pending = pendingSendsByConversationID[conversationID],
              let index = pending.firstIndex(where: { $0.clientRequestID == clientRequestID }) else {
            return
        }
        pending[index].isExpired = true
        pendingSendsByConversationID[conversationID] = pending
    }

    mutating func stamp(
        _ observations: [ProviderTranscriptObservation],
        for conversationID: RemoteConversationID,
        usesClaudeFileTimestamps: Bool = false
    ) -> [ProviderTranscriptObservation] {
        guard pendingSendsByConversationID[conversationID]?.isEmpty == false else {
            // Keep dictionary membership equivalent to live correlation work.
            // This also repairs any empty queue left by an older code path.
            pendingSendsByConversationID.removeValue(forKey: conversationID)
            return observations
        }
        return observations.map { observation in
            guard case .transcript(.userMessage(let payload)) = observation.payload,
                  payload.origin == .unknown else {
                return observation
            }
            let trimmed = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let echoTime = usesClaudeFileTimestamps ? observation.timestamp : .distantFuture
            guard let pending = takeConfirmingSend(text: trimmed, at: echoTime, for: conversationID) else {
                return observation
            }
            var stampedPayload = payload
            if let displayText = pending.displayText {
                // The text names each file; the paths of the files that the
                // Mac stored, which the delivered text lists, stay with the
                // message for a chat that shows the files themselves.
                stampedPayload.attachmentPaths = CoordinatorMessageHeader.attachedFiles(in: payload.text)?.paths
                stampedPayload.text = displayText
            }
            stampedPayload.origin = .remote
            stampedPayload.clientRequestID = pending.clientRequestID
            stampedPayload.deliveryMode = pending.deliveryMode == .prompt ? nil : pending.deliveryMode
            var stamped = observation
            stamped.payload = .transcript(.userMessage(stampedPayload))
            return stamped
        }
    }

    /// Settles the send that a provider returned under the send's own ID. A
    /// provider that Toastty gives each message as data names the message in
    /// its receipt, so no text is compared and no other send is touched.
    mutating func stampReceipt(
        _ observation: ProviderTranscriptObservation,
        for conversationID: RemoteConversationID
    ) -> ProviderTranscriptObservation {
        guard case .transcript(.userMessage(var payload)) = observation.payload,
              let clientRequestID = payload.clientRequestID,
              var pending = pendingSendsByConversationID[conversationID],
              let index = pending.firstIndex(where: { $0.clientRequestID == clientRequestID }) else {
            return observation
        }
        let send = pending.remove(at: index)
        store(pending, for: conversationID)
        if let displayText = send.displayText {
            payload.attachmentPaths = CoordinatorMessageHeader.attachedFiles(in: payload.text)?.paths
            payload.text = displayText
        }
        payload.origin = .remote
        payload.deliveryMode = send.deliveryMode == .prompt ? nil : send.deliveryMode
        var stamped = observation
        stamped.payload = .transcript(.userMessage(payload))
        return stamped
    }

    /// Delivery and provider logs are ordered, so normally only the oldest
    /// eligible send can confirm against the next user message; a mismatch
    /// expires it rather than misattributing a later identical local message.
    /// An expired send breaks that order: its late echo can arrive at any
    /// point, or never. While one is pending, a user message confirms
    /// whichever pending send has its text and consumes no other send. A user
    /// message that matches nothing ends every eligible expired send's chance to
    /// confirm, so a much later identical message cannot claim one.
    private mutating func takeConfirmingSend(
        text: String,
        at echoTime: Date,
        for conversationID: RemoteConversationID
    ) -> PendingSend? {
        guard var pendingSends = pendingSendsByConversationID[conversationID],
              let firstEligible = pendingSends.firstIndex(where: { $0.earliestEchoAt <= echoTime }) else {
            return nil
        }
        let match: PendingSend?
        if pendingSends.contains(where: { $0.isExpired && $0.earliestEchoAt <= echoTime }) {
            match = pendingSends.firstIndex {
                $0.trimmedText == text && $0.earliestEchoAt <= echoTime
            }.map { pendingSends.remove(at: $0) }
            if match == nil {
                pendingSends.removeAll { $0.isExpired && $0.earliestEchoAt <= echoTime }
            }
        } else {
            let oldest = pendingSends.remove(at: firstEligible)
            match = oldest.trimmedText == text ? oldest : nil
        }
        store(pendingSends, for: conversationID)
        return match
    }

    private mutating func store(_ pendingSends: [PendingSend], for conversationID: RemoteConversationID) {
        if pendingSends.isEmpty {
            pendingSendsByConversationID.removeValue(forKey: conversationID)
        } else {
            pendingSendsByConversationID[conversationID] = pendingSends
        }
    }
}

/// Long-lived host service composing the remote-access gateway: device store,
/// audit log, request handler, loopback listener, the session-registry
/// adapter, and — for Codex conversations — the live transcript projection
/// fed by rollout-file tailers.
enum RemoteAccessActivationState: Equatable, Sendable {
    case off
    case starting
    case ready(port: UInt16)
    case failed(message: String)

    var isEnabled: Bool {
        switch self {
        case .starting, .ready:
            true
        case .off, .failed:
            false
        }
    }

    var isReady: Bool {
        if case .ready = self {
            return true
        }
        return false
    }
}

@MainActor
final class RemoteAccessService: ObservableObject {
    typealias TailnetServeSetup = @Sendable (_ port: UInt16, _ configuredOrigin: String, _ configureIfNeeded: Bool) async throws -> String

    @Published private(set) var activationState: RemoteAccessActivationState = .off {
        didSet {
            guard oldValue.isEnabled != activationState.isEnabled else { return }
            gatewayFollowsPanelsSince = activationState.isEnabled ? Date() : nil
        }
    }
    /// When the gateway began to follow every agent panel, while it is on.
    private var gatewayFollowsPanelsSince: Date?
    @Published private(set) var tailnetSetupState: RemoteAccessTailnetSetupState = .unchecked
    @Published private(set) var deviceManagementError: String?
    @Published private(set) var currentPairingCode: RemotePairingCode?
    @Published private(set) var currentNativePairingOffer: RemoteNativePairingOffer?
    @Published private(set) var currentNativePairingQRCode: NSImage?
    @Published private(set) var nativePairingError: String?
    @Published private(set) var devices: [RemoteDeviceRecord] = []
    @Published private(set) var connectedClientCount: Int = 0
    @Published private(set) var connectedNativeClientCount: Int = 0
    /// Active-conversation exceptions to the default-on remote-write policy.
    @Published private var sessionWritePolicy = RemoteSessionWritePolicy()
    /// Supported conversations shown by the per-session write controls.
    @Published private(set) var writeControllableSessions: [RemoteConversationSummary] = []
    @Published var tailnetOrigin: String {
        didSet {
            RemoteAccessPreferences.persistTailnetOrigin(tailnetOrigin)
            refreshHandlerConfiguration()
            if tailnetOrigin != oldValue, isApplyingSetupOrigin == false {
                invalidateTailnetSetup(preservingBlockingFailure: true)
            }
            if tailnetOrigin != oldValue, currentNativePairingOffer != nil {
                cancelNativePairingOffer()
            }
        }
    }

    private let panelMetadataCache = RemotePanelMetadataCache()
    private var panelMetadataPollTask: Task<Void, Never>?
    private let previewScratchpadDirectory: URL
    private let store: AppStore
    private let annotationStyleStore: AnnotationStyleStore
    /// The task board the snapshot projects for clients; `nil` without a
    /// task system.
    private let taskBoard: TaskBoardStore?
    /// The board the last session list carried, so a board change that
    /// alters nothing a client sees sends nothing.
    private var lastBroadcastTaskBoard: RemoteTaskBoard?
    private var taskBoardBroadcastTask: Task<Void, Never>?
    private let sessionRuntimeStore: SessionRuntimeStore
    private let terminalRuntimeRegistry: TerminalRuntimeRegistry
    private let deviceStore: RemoteDeviceStore
    private let pushConfiguration: RemotePushConfiguration?
    private let pushRelay: any RemotePushRelaying
    private let pushMacPresence: @MainActor () -> RemotePushMacPresence
    private var pushTasksByEventID: [UUID: Task<Void, Never>] = [:]
    private var pushCleanupTask: Task<Void, Never>?
    private var nextPushCleanupIndex = 0
    private var pushCleanupRequestedWhileRunning = false
    private var pushForegroundObserver: AnyCancellable?
    private let taskAlerts: RemoteTaskAlerts
    private var taskAlertLoop: Task<Void, Never>?
    private let auditLog: RemoteAccessAuditLog
    private let projectionStore = RemoteConversationProjectionStore()
    private let facadeBridge = RemoteAccessFacadeBridge()
    private let attachmentStore: RemoteMessageAttachmentStore
    /// Where the gateway stores the files that devices send.
    let attachmentStoreDirectoryURL: URL
    private let sendBridge = RemoteAccessSendBridge()
    private let questionAnswerBridge = RemoteAccessQuestionAnswerBridge()
    private let readAcknowledgementBridge = RemoteAccessReadAcknowledgementBridge()
    private let workspaceDoneBridge = RemoteAccessWorkspaceDoneBridge()
    private let conversationFlagBridge = RemoteAccessConversationFlagBridge()
    private let conversationCloseBridge = RemoteAccessConversationCloseBridge()
    private let sessionCloseController: SessionCloseController?
    /// When a phone message or stop, or an in-app send, last reached each
    /// panel. This delivery bypasses local-input tracking, so an exit after
    /// the turn asks here.
    private var lastRemoteInputAtByPanelID: [UUID: Date] = [:]
    /// When a person last acted on each panel through this service: a phone
    /// user sent or queued a message, steered, or stopped, or a person sent
    /// from an in-app composer. The later delivery of a queued message is
    /// Toastty's action and does not move it. An in-app send that no person
    /// made does not move it either.
    private var lastRemoteUserInputAtByPanelID: [UUID: Date] = [:]
    /// When Toastty last typed a message into each panel without a
    /// confirmed Return, for any sender.
    private var lastUnconfirmedDeliveryAtByPanelID: [UUID: Date] = [:]
    /// When Toastty last typed a message or a steer into each panel's
    /// prompt, for any sender, with or without a confirmed Return. A stop, a
    /// refused send or a message still in the queue does not move it.
    private var lastPromptDeliveryAtByPanelID: [UUID: Date] = [:]
    private let queueUpdateBridge = RemoteAccessQueueUpdateBridge()
    private let interruptBridge = RemoteAccessInterruptBridge()
    private let localDraftReleaseBridge = RemoteAccessLocalDraftReleaseBridge()
    private let sessionStartBridge = RemoteAccessSessionStartBridge()
    private var sessionStarter: RemoteSessionStarter?
    private var taskActionRunner: RemoteTaskActionRunner?
    private let taskCreateBridge = RemoteAccessTaskCreateBridge()
    private var taskCreator: RemoteTaskCreator?
    private var coordinatorSender: RemoteCoordinatorSender?
    private let coordinatorChatReadBridge = RemoteAccessCoordinatorChatReadBridge()
    /// The coordinator chat's read point, which the coordinator's workspace
    /// carries to devices. `nil` on a Mac without the coordinator, which
    /// does not advertise it.
    private var coordinatorChatReadThrough: CoordinatorChatReadThrough?
    private var coordinatorChatReadObserver: AnyCancellable?
    private let coordinatorQuietDigestsBridge = RemoteAccessCoordinatorQuietDigestsBridge()
    private let coordinatorConversationEventsBridge = RemoteAccessCoordinatorConversationEventsBridge()
    /// The keys of the coordinator's quiet digests. `nil` on a Mac without
    /// the coordinator, which does not advertise them.
    private var coordinatorQuietDigestKeys: (() -> [String])?
    private var coordinatorQuietDigestsObserver: AnyCancellable?
    private let coordinatorQueueBridge = RemoteAccessCoordinatorQueueBridge()
    private let finishedTasksBridge = RemoteAccessFinishedTasksBridge()
    /// The finished tasks that the board's revision last named, so a board
    /// built for each change hashes them only when they change.
    private var lastFinishedTasks: RemoteFinishedTasks?
    private let coordinatorCardMessagesBridge = RemoteAccessCoordinatorCardMessagesBridge()
    private let coordinatorCardMessageIndex = RemoteCoordinatorCardMessageIndex()
    /// The coordinator whose own queue paired devices read. `nil` on a Mac
    /// without the coordinator, which does not advertise the queue.
    private weak var coordinatorQueueController: CoordinatorController?
    private var coordinatorQueueObserver: AnyCancellable?
    private var coordinatorTypedObserver: AnyCancellable?
    /// The replies that the coordinator's controller typed lately
    /// (`noteCoordinatorTyped`).
    private var coordinatorTypedReplies: [(text: String, typedAt: Date)] = []
    private var coordinator = RemoteInputCoordinator()
    /// Messages held for the next open prompt, per conversation.
    private var sendQueue = RemoteSendQueue() {
        didSet { noteCoordinatorDeviceQueue() }
    }
    /// What `noteCoordinatorDeviceQueue` last gave the coordinator.
    private var reportedCoordinatorDeviceMessages: [CoordinatorController.DeviceQueuedMessage] = []
    /// Staged attachment directories owned by queued entries, so a removed or
    /// expired entry can release its files.
    private var stagedAttachmentsByQueuedRequest: [QueuedRequestKey: RemoteMessageAttachmentStore.Staged] = [:]
    /// A queued message. Its request ID is unique only in its conversation.
    private struct QueuedRequestKey: Hashable {
        let conversationID: RemoteConversationID
        let clientRequestID: String

        init(_ request: RemoteMessageSendRequest) {
            conversationID = request.conversationID
            clientRequestID = request.clientRequestID
        }
    }
    /// Limit Steer to providers that can read text during the running turn.
    /// Claude Code labels it queued, but reads it after active tool calls
    /// finish. Toastty's queue instead waits for the next open prompt.
    static let steerCapableProviders: Set<AgentKind> = [.codex, .claude]
    private let handler: RemoteGatewayRequestHandler
    private let server: any RemoteAccessGatewayServing
    private let port: UInt16
    private let tailnetServeSetup: TailnetServeSetup
    private var tailnetSetupTask: Task<Void, Never>?
    private var tailnetSetupTaskID: UUID?
    private var tailnetSetupGeneration: UInt64 = 0
    private var isApplyingSetupOrigin = false
    private enum TailnetSetupIntent: Equatable {
        case verify
        case configure
    }
    private var pendingTailnetSetupIntent: TailnetSetupIntent?
    private var conversationTrackingCancellables: Set<AnyCancellable> = []
    /// Observers that only the gateway needs. They run while it is on.
    private var gatewayObservationCancellables: Set<AnyCancellable> = []
    private struct LocalSubscriptionState {
        var panelID: UUID
        var since = Date()
        var changes: AsyncStream<Void>.Continuation
        /// The summary the subscriber was last told about.
        var publishedSummary: RemoteConversationSummary?
        /// See `LocalConversationSubscription.onStop`.
        var onStop: (@MainActor () -> Void)?
    }
    /// In-app subscribers, by subscription. With the gateway off, only their
    /// panels are tracked.
    private var localSubscriptions: [UUID: LocalSubscriptionState] = [:]
    private var storeActionObserverToken: UUID?
    private var conversationTrackingGeneration: UInt64 = 0
    private var sessionListBroadcastTask: Task<Void, Never>?
    /// Whether `syncConversations` runs, and whether the session list changed
    /// meanwhile.
    private var holdsSessionListBroadcast = false
    private var heldSessionListBroadcast = false
    /// The task spaces the last broadcast session list told clients to hide
    /// the done checkbox for.
    private var publishedDoneMarkRefusals: Set<UUID> = []
    private var localDraftEpochBroadcastTask: Task<Void, Never>?
    private let claudePromptStabilizationDelay: Duration
    private let sendConfirmationTimeout: Duration
    /// A steer's confirming user message arrives when the provider next reads
    /// its input, which can be well after a long tool call.
    private let steerConfirmationTimeout: Duration
    /// Codex writes `task_started` before the user message, and pre-turn work
    /// such as automatic context compaction can separate them by more than a
    /// minute. While a Codex turn that started after the send is running, a
    /// send stays pending up to this long after acceptance.
    private let codexTurnConfirmationTimeout: Duration
    private let localDraftEpochBroadcastInterval: Duration

    private struct RemotePresentationDiagnosticState: Equatable {
        var provider: AgentKind
        var workspaceID: UUID?
        var panelID: UUID?
        var lifecycleState: RemoteSessionState
        var presentationStatus: RemoteSessionPresentationStatus?
        var isUnread: Bool
    }
    private var loggedPresentationStateByConversationID: [
        RemoteConversationID: RemotePresentationDiagnosticState
    ] = [:]

    private struct PromptStabilizationWork {
        var token: ConversationPromptStabilizationToken
        var task: Task<Void, Never>
    }
    private var promptStabilizationWorkByConversationID: [
        RemoteConversationID: PromptStabilizationWork
    ] = [:]

    private var resumePromptStabilizationByConversationID: [
        RemoteConversationID: (confirmation: ManagedNativeSessionBindingConfirmation, task: Task<Void, Never>)
    ] = [:]

    private struct PendingSendConfirmationKey: Hashable {
        var conversationID: RemoteConversationID
        var clientRequestID: String
    }
    private struct PendingSendConfirmationWork {
        var acceptedAt: Date
        var task: Task<Void, Never>
        /// A Codex turn that started after this send was accepted and has not
        /// ended yet. The inner value is the provider turn ID, when known.
        var runningCodexTurnID: String??
        /// The normal deadline passed while `runningCodexTurnID` was set, so
        /// the end of that turn decides the outcome.
        var isWaitingForCodexTurn = false
        /// The open prompt this send consumed with a confirmed Return. Nil
        /// for a steer, and for a send whose Return was not confirmed: its
        /// text may still be in the agent's composer.
        var consumedPromptEpoch: RemoteInputEpoch?
    }
    private var pendingSendConfirmationWork: [
        PendingSendConfirmationKey: PendingSendConfirmationWork
    ] = [:]

    private let coordinatorPageCacheURL: URL
    private var tailersByConversationID: [RemoteConversationID: RemoteTranscriptTailer] = [:]
    /// Conversations whose replay from the start changed the projection
    /// without broadcasting it; each gets one resnapshot when it catches up.
    private var conversationIDsAwaitingReplayResnapshot: Set<RemoteConversationID> = []
    /// The agents that Toastty runs as its own processes, by the panel that
    /// holds each one's conversation. See `DirectConversationSession`.
    private var directSessionsByPanelID: [UUID: any DirectConversationSession] = [:]
    /// For each conversation of a direct session, the runtime binding whose
    /// projector got the session's state, and the moment it got it. The
    /// transcript file gives the conversation's history up to that moment.
    /// The session gives everything after it.
    private var directSessionSyncByConversationID: [RemoteConversationID: (bindingID: UUID, at: Date)] = [:]
    /// Gives a direct session's live text to the paired devices.
    private lazy var liveTextBroadcaster = RemoteLiveTextBroadcaster { [weak self] liveText in
        self?.server.broadcastLiveText(liveText) ?? 0
    }
    private var activeSessionIDByConversationID: [RemoteConversationID: String] = [:]
    private var panelIDByConversationID: [RemoteConversationID: UUID] = [:]
    private var conversationIDByPanelID: [UUID: RemoteConversationID] = [:]
    private var controlCPromptEpochByConversationID: [RemoteConversationID: RemoteInputEpoch] = [:]
    private struct ProviderFeedIdentity: Equatable {
        var provider: AgentKind
        var nativeSessionID: String
        var snapshotID: String
    }
    private var providerFeedIdentityByConversationID: [
        RemoteConversationID: ProviderFeedIdentity
    ] = [:]
    private var providerFeedLastFingerprintByConversationID: [
        RemoteConversationID: String
    ] = [:]
    private var bootstrappedPromptAuthorityByConversationID: [
        RemoteConversationID: BootstrappedPromptAuthority
    ] = [:]
    /// Pending remote sends awaiting their confirming user message in the
    /// projection, oldest first, keyed by conversation.
    private var pendingSendCorrelator = RemotePendingSendCorrelator()

    var isEnabled: Bool {
        activationState.isEnabled
    }

    var isReady: Bool {
        activationState.isReady
    }

    /// Conversation tracking runs while the gateway is on or an in-app
    /// subscriber holds a panel. With no subscriber this equals `isEnabled`.
    private var isTrackingConversations: Bool {
        isEnabled || localSubscriptions.isEmpty == false
    }

    /// The gateway tracks every agent panel. Without it, only the panels of
    /// in-app subscribers are tracked.
    private func tracksPanel(_ panelID: UUID) -> Bool {
        isEnabled || localSubscriptions.values.contains { $0.panelID == panelID }
    }

    var listeningPort: UInt16? {
        guard case .ready(let port) = activationState else { return nil }
        return port
    }

    var startupError: String? {
        guard case .failed(let message) = activationState else { return nil }
        return message
    }

    var canIssueNativePairingOffer: Bool {
        isReady && tailnetSetupState.permitsPairing && publicGatewayURL != nil
    }

    init(
        store: AppStore,
        annotationStyleStore: AnnotationStyleStore,
        taskBoard: TaskBoardStore? = nil,
        sessionRuntimeStore: SessionRuntimeStore,
        terminalRuntimeRegistry: TerminalRuntimeRegistry,
        runtimePaths: ToasttyRuntimePaths,
        sessionLauncher: (any RemoteSessionLaunching)? = nil,
        sessionCloseController: SessionCloseController? = nil,
        sessionExitController: SessionExitController? = nil,
        taskCoordinator: (any RemoteTaskCreating)? = nil,
        quickEntryController: QuickEntryController? = nil,
        port: UInt16? = nil,
        initiallyEnabled: Bool = RemoteAccessPreferences.loadEnabled(),
        claudePromptStabilizationDelay: Duration = .milliseconds(500),
        sendConfirmationTimeout: Duration = .seconds(10),
        steerConfirmationTimeout: Duration = .seconds(180),
        codexTurnConfirmationTimeout: Duration = .seconds(300),
        localDraftEpochBroadcastInterval: Duration = .milliseconds(500),
        pushConfiguration: RemotePushConfiguration? = .configured(),
        pushRelay: any RemotePushRelaying = RemotePushRelayClient(),
        pushMacPresence: @escaping @MainActor () -> RemotePushMacPresence = { .current() },
        taskAlerts: RemoteTaskAlerts = RemoteTaskAlerts(),
        tailnetServeSetup: @escaping TailnetServeSetup = { port, configuredOrigin, configureIfNeeded in
            try await TailscaleServeSetup().run(
                port: port,
                configuredOrigin: configuredOrigin,
                configureIfNeeded: configureIfNeeded
            )
        },
        gatewayServerFactory: (RemoteGatewayRequestHandler) -> any RemoteAccessGatewayServing = {
            RemoteAccessGatewayServer(handler: $0)
        }
    ) {
        let attachmentStoreDirectoryURL = runtimePaths.remoteAccessDirectoryURL.appendingPathComponent("attachments", isDirectory: true)
        self.attachmentStoreDirectoryURL = attachmentStoreDirectoryURL
        self.attachmentStore = RemoteMessageAttachmentStore(
            root: attachmentStoreDirectoryURL,
            otherWaitingUploads: { [coordinatorQueueBridge] in await coordinatorQueueBridge.namedUploads() }
        )
        coordinatorPageCacheURL = runtimePaths.configDirectoryURL.appendingPathComponent("coordinator-transcript-page.json")
        self.previewScratchpadDirectory = runtimePaths.scratchpadDocumentsDirectoryURL
        self.store = store
        self.annotationStyleStore = annotationStyleStore
        self.taskBoard = taskBoard
        self.sessionRuntimeStore = sessionRuntimeStore
        self.terminalRuntimeRegistry = terminalRuntimeRegistry
        self.sessionCloseController = sessionCloseController
        self.port = port ?? RemoteAccessPreferences.loadPort(runtimePaths: runtimePaths)
        self.tailnetServeSetup = tailnetServeSetup
        self.claudePromptStabilizationDelay = claudePromptStabilizationDelay
        self.sendConfirmationTimeout = sendConfirmationTimeout
        self.steerConfirmationTimeout = steerConfirmationTimeout
        self.codexTurnConfirmationTimeout = codexTurnConfirmationTimeout
        self.localDraftEpochBroadcastInterval = localDraftEpochBroadcastInterval
        self.pushConfiguration = pushConfiguration
        self.pushRelay = pushRelay
        self.pushMacPresence = pushMacPresence
        self.taskAlerts = taskAlerts
        self.tailnetOrigin = RemoteAccessPreferences.loadTailnetOrigin() ?? ""
        self.deviceStore = RemoteDeviceStore(fileURL: runtimePaths.remoteAccessDevicesFileURL)
        self.auditLog = RemoteAccessAuditLog(fileURL: runtimePaths.remoteAccessAuditFileURL)
        self.handler = RemoteGatewayRequestHandler(
            deviceStore: deviceStore,
            auditLog: auditLog,
            facade: facadeBridge,
            configuration: RemoteGatewayConfiguration(allowedOrigins: []),
            sendHandler: { [sendBridge] request, device in
                sendBridge.send(request, device: device)
            },
            questionAnswerHandler: { [questionAnswerBridge] request, device in
                questionAnswerBridge.answer(request, device: device)
            },
            readAcknowledgementHandler: { [readAcknowledgementBridge] request, device in
                readAcknowledgementBridge.acknowledge(request, device: device)
            },
            workspaceDoneHandler: { [workspaceDoneBridge] request, device in
                workspaceDoneBridge.setDone(request, device: device)
            },
            conversationFlagHandler: { [conversationFlagBridge] request, device in
                conversationFlagBridge.setFlag(request, device: device)
            },
            conversationCloseHandler: { [conversationCloseBridge] request, device in
                conversationCloseBridge.close(request, device: device)
            },
            queueUpdateHandler: { [queueUpdateBridge] request, device in
                queueUpdateBridge.update(request, device: device)
            },
            interruptHandler: { [interruptBridge] request, device in
                interruptBridge.interrupt(request, device: device)
            },
            localDraftReleaseHandler: { [localDraftReleaseBridge] request, device in
                localDraftReleaseBridge.release(request, device: device)
            }
        )
        self.server = gatewayServerFactory(handler)
        handler.previewHandler = { [weak self] operation in
            guard let self else { return operation.errorResponse(.stale) }
            return await self.resolvePreview(operation)
        }
        handler.attachmentSendHandler = { [weak self] request, device in
            guard let self else { return .rejected(reason: .notBound) }
            return await self.performRemoteAttachmentSend(request, device: device)
        }
        Task { [attachmentStore] in try? await attachmentStore.cleanup() }
        panelMetadataCache.onChange = { [weak self] in self?.scheduleSessionListBroadcast() }
        self.devices = deviceStore.devices
        facadeBridge.service = self
        sendBridge.service = self
        questionAnswerBridge.service = self
        readAcknowledgementBridge.service = self
        coordinatorChatReadBridge.service = self
        coordinatorQuietDigestsBridge.service = self
        coordinatorQueueBridge.service = self
        finishedTasksBridge.service = self
        coordinatorCardMessagesBridge.service = self
        coordinatorConversationEventsBridge.service = self
        workspaceDoneBridge.service = self
        conversationFlagBridge.service = self
        conversationCloseBridge.service = self
        queueUpdateBridge.service = self
        interruptBridge.service = self
        localDraftReleaseBridge.service = self
        sessionStartBridge.service = self
        sessionExitController?.remoteInputProbe = self
        sessionStarter = RemoteSessionStarter(
            store: store,
            launcher: sessionLauncher,
            attachmentStore: attachmentStore,
            deviceMayStart: { [weak self] deviceID in
                guard let self, self.isEnabled else { return false }
                return self.deviceStore.devices.first { $0.id == deviceID }?.canStartSessions ?? false
            },
            recentModels: { [weak self] provider in self?.recentModels(for: provider) ?? [] },
            publishSessionList: { [weak self] in self?.syncConversations() },
            sessionStartedInNewTab: { [weak sessionExitController] sessionID in
                sessionExitController?.markClosesPaneOnCleanExit(sessionID: sessionID)
            }
        )
        handler.sessionStartOptionsHandler = { [sessionStartBridge] request, device in
            sessionStartBridge.options(request, device: device)
        }
        handler.sessionStartHandler = { [weak self] request, device in
            guard let starter = self?.sessionStarter else { return .rejected(reason: .launchFailed) }
            return await starter.start(request, device: device)
        }
        taskActionRunner = RemoteTaskActionRunner(
            coordinator: { [weak taskBoard] in taskBoard?.coordinator },
            deviceMayAct: { [weak self] deviceID in
                guard let self, self.isEnabled else { return false }
                return self.deviceStore.devices.first { $0.id == deviceID }?.canActOnTasks ?? false
            },
            currentTask: { [weak self] taskID in self?.currentTask(id: taskID) }
        )
        handler.taskActionHandler = { [weak self] request, device in
            guard let self, self.isEnabled, let runner = self.taskActionRunner else {
                return .rejected(reason: .tasksUnavailable, message: nil)
            }
            return await runner.perform(request, device: device)
        }
        // The board names the finished tasks' revision; a device reads them
        // here for the chips of links to them.
        handler.finishedTasksHandler = { [finishedTasksBridge] in
            finishedTasksBridge.finishedTasks()
        }
        // The coordinator's workspace names the revision of its messages with
        // cards; a device reads them here for the rows of cards that wait.
        handler.coordinatorCardMessagesHandler = { [coordinatorCardMessagesBridge] in
            coordinatorCardMessagesBridge.messages()
        }
        handler.taskArchiveCheckHandler = { [weak self] request, _ in
            guard let self, self.isEnabled, let runner = self.taskActionRunner else {
                return .rejected(reason: .tasksUnavailable, message: nil)
            }
            return await runner.archiveCheck(request)
        }
        if let taskCoordinator, let quickEntryController {
            taskCreateBridge.service = self
            taskCreator = RemoteTaskCreator(
                coordinator: taskCoordinator,
                choices: { [weak quickEntryController] in
                    quickEntryController?.currentChoices(includeProfile: RemoteTaskCreator.offersProfile)
                        ?? QuickEntryChoices(workspaces: [], profiles: [], frequentPresets: [])
                },
                recordCreatedTask: { [weak quickEntryController] preset, workspaceID in
                    quickEntryController?.recordCreatedTask(preset: preset, workspaceID: workspaceID)
                },
                attachmentStore: attachmentStore,
                deviceMayCreate: { [weak self] deviceID in
                    guard let self, self.isEnabled else { return false }
                    return self.deviceStore.devices.first { $0.id == deviceID }?.canStartSessions ?? false
                }
            )
            handler.taskCreateOptionsHandler = { [taskCreateBridge] request, device in
                taskCreateBridge.options(request, device: device)
            }
            handler.taskCreateHandler = { [weak self] request, device in
                guard let creator = self?.taskCreator else { return .rejected(reason: .createFailed, message: nil) }
                return await creator.create(request, device: device)
            }
            // Only a Mac with the coordinator's controller advertises a send
            // to it. Whether a coordinator workspace exists now, the options
            // and each send say.
            if taskBoard?.coordinator?.coordinatorController != nil {
                coordinatorSender = RemoteCoordinatorSender(
                    coordinator: { [weak taskBoard] in taskBoard?.coordinator?.coordinatorController },
                    choices: { [weak quickEntryController] in
                        quickEntryController?.currentChoices(includeProfile: RemoteTaskCreator.offersProfile)
                            ?? QuickEntryChoices(workspaces: [], profiles: [], frequentPresets: [])
                    },
                    attachmentStore: attachmentStore,
                    deviceMaySend: { [weak self] deviceID in
                        guard let self, self.isEnabled else { return false }
                        return self.deviceStore.devices.first { $0.id == deviceID }?.canStartSessions ?? false
                    }
                )
                handler.coordinatorSendHandler = { [weak self] request, device in
                    guard let self, self.isEnabled, let sender = self.coordinatorSender else {
                        return .rejected(reason: .noCoordinator, message: nil)
                    }
                    return await sender.send(request, device: device)
                }
            }
        }
        // The coordinator chat's read point lives with the coordinator's
        // controller, so only a Mac with one advertises it.
        if let coordinatorController = taskBoard?.coordinator?.coordinatorController {
            installCoordinatorChatRead(coordinatorController.chatReadThrough)
            installCoordinatorQuietDigests(from: coordinatorController)
            installCoordinatorQueue(from: coordinatorController)
            installCoordinatorAttachmentImages(folders: [coordinatorController.attachments.directoryURL, attachmentStoreDirectoryURL])
        }
        handler.onDevicePaired = { [weak self] device in
            guard let self else { return }
            switch device.authKind {
            case .browser:
                self.currentPairingCode = nil
            case .native:
                self.currentNativePairingOffer = nil
                self.currentNativePairingQRCode = nil
                self.nativePairingError = nil
            }
            self.deviceManagementError = nil
            self.refreshDevices()
            self.retryPushCleanup()
        }
        handler.onPushRegistrationChanged = { [weak self] in self?.retryPushCleanup() }
        sessionRuntimeStore.onActionableEvent = { [weak self] event in self?.sendPushNotification(for: event) }
        pushForegroundObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.retryPushCleanup() }

        server.onWebSocketCountsChanged = { [weak self] counts in
            guard let self else { return }
            let previousCount = self.connectedClientCount
            let previousNativeCount = self.connectedNativeClientCount
            self.connectedClientCount = counts.total
            self.connectedNativeClientCount = counts.native
            self.updatePanelMetadataPolling()
            if counts.total > previousCount {
                // A fresh subscriber gets the current snapshot immediately
                // instead of waiting for the next registry change.
                self.broadcastSessionList()
            }
            self.liveTextBroadcaster.noteNativeClients(
                connected: counts.native > 0,
                newClient: counts.native > previousNativeCount
            )
        }
        server.onListenerReady = { [weak self] port in
            guard let self else { return }
            guard case .starting = self.activationState else {
                // A cancelled startup must never leave a late listener alive.
                // The concrete server also rejects stale listener identities;
                // this keeps the service contract fail-closed for any server.
                if self.isEnabled == false {
                    self.server.stop()
                }
                return
            }
            self.activationState = .ready(port: port)
            self.auditLog.record(RemoteAccessAuditEntry(at: Date(), action: .remoteAccessEnabled))
            self.startPendingTailnetSetupIfReady()
        }
        server.onListenerFailed = { [weak self] failure in
            guard let self, self.isEnabled else { return }
            self.failActivation(failure)
        }
        server.onDeviceRevoked = { [weak self] _ in
            self?.deviceManagementError = nil
            self?.refreshDevices()
            self?.retryPushCleanup()
        }

        refreshHandlerConfiguration()
        retryPushCleanup()
        if initiallyEnabled {
            setEnabled(true, persist: false)
        }
    }

    // MARK: - Kill switch

    func setEnabled(_ enabled: Bool, persist: Bool = true) {
        if persist {
            RemoteAccessPreferences.persistEnabled(enabled)
        }
        if enabled {
            guard isEnabled == false else { return }
            activationState = .starting
            RemoteAccessPreferences.discardLegacyWriteEnabledConversations()
            beginGatewayObservation()
            beginConversationTracking()
            syncConversations(broadcast: false)
            do {
                try server.start(port: port)
            } catch {
                failActivation(RemoteAccessListenerFailure(error))
                ToasttyLog.error(
                    "Remote access gateway failed to start",
                    category: .automation
                )
            }
        } else {
            invalidateTailnetSetup()
            let shouldAudit = activationState != .off
            activationState = .off
            for task in pushTasksByEventID.values { task.cancel() }
            pushTasksByEventID.removeAll()
            sessionListBroadcastTask?.cancel()
            sessionListBroadcastTask = nil
            server.stop()
            invalidatePairingCode()
            cancelNativePairingOffer()
            endGatewayObservation()
            endOrNarrowConversationTracking()
            connectedClientCount = 0
            connectedNativeClientCount = 0
            if shouldAudit {
                auditLog.record(RemoteAccessAuditEntry(at: Date(), action: .remoteAccessDisabled))
            }
        }
    }

    private func failActivation(_ failure: RemoteAccessListenerFailure) {
        guard activationState != .off else { return }
        invalidateTailnetSetup()
        activationState = .failed(
            message: failure.recoveryMessage(port: port)
        )
        for task in pushTasksByEventID.values { task.cancel() }
        pushTasksByEventID.removeAll()
        sessionListBroadcastTask?.cancel()
        sessionListBroadcastTask = nil
        server.stop()
        invalidatePairingCode()
        cancelNativePairingOffer()
        endGatewayObservation()
        endOrNarrowConversationTracking()
        connectedClientCount = 0
        connectedNativeClientCount = 0
    }

    // MARK: - Private tailnet setup

    /// Only a settings action requests a Serve change. Restoration and other
    /// setEnabled callers keep their existing listener-only behavior.
    func setEnabledFromSettings(_ enabled: Bool, persist: Bool = true) {
        if enabled {
            setUpTailnetAccess(persistEnabled: persist)
        } else {
            setEnabled(false, persist: persist)
        }
    }

    func setUpTailnetAccess(persistEnabled: Bool = true) {
        invalidateTailnetSetup()
        pendingTailnetSetupIntent = .configure
        tailnetSetupState = .waitingForListener
        cancelNativePairingOffer()
        // Prepare the intent before start, because a server can report ready
        // synchronously from start(port:).
        if isEnabled == false {
            setEnabled(true, persist: persistEnabled)
        }
        startPendingTailnetSetupIfReady()
    }

    /// Settings can inspect a restored or manual configuration without making
    /// changes. Failed attempts need an explicit retry, so appearance does not
    /// discard an approval link or disrupt pairing through a manual setup.
    func verifyTailnetSetupIfNeeded() {
        guard isReady, tailnetSetupTask == nil, tailnetSetupState == .unchecked else { return }
        pendingTailnetSetupIntent = .verify
        cancelNativePairingOffer()
        startPendingTailnetSetupIfReady()
    }

    private func invalidateTailnetSetup(preservingBlockingFailure: Bool = false) {
        tailnetSetupGeneration &+= 1
        pendingTailnetSetupIntent = nil
        tailnetSetupTask?.cancel()
        // Keep the task until it finishes. A retry must not overlap a process
        // that is still completing cancellation.
        if preservingBlockingFailure,
           case .failed = tailnetSetupState,
           tailnetSetupState.permitsPairing == false {
            // An origin edit cannot remove a known Funnel or mapping conflict.
            // Only an explicit setup attempt can verify that it was resolved.
            return
        }
        tailnetSetupState = .unchecked
    }

    private func startPendingTailnetSetupIfReady() {
        guard tailnetSetupTask == nil,
              let intent = pendingTailnetSetupIntent,
              let listeningPort else { return }
        pendingTailnetSetupIntent = nil
        let configureIfNeeded = intent == .configure
        let originAtStart = tailnetOrigin
        let generation = tailnetSetupGeneration
        let taskID = UUID()
        tailnetSetupTaskID = taskID
        tailnetSetupState = configureIfNeeded ? .configuring : .checking
        tailnetSetupTask = Task { [weak self, tailnetServeSetup] in
            let result: Result<String, TailscaleServeSetupError>?
            do {
                let origin = try await tailnetServeSetup(listeningPort, originAtStart, configureIfNeeded)
                result = .success(origin)
            } catch is CancellationError {
                result = nil
            } catch let error as TailscaleServeSetupError {
                result = .failure(error)
            } catch {
                result = .failure(.statusUnavailable)
            }
            guard let self else { return }
            if Task.isCancelled == false,
               generation == self.tailnetSetupGeneration,
               self.listeningPort == listeningPort,
               self.tailnetOrigin == originAtStart {
                switch result {
                case .success(let origin)?:
                    if originAtStart.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.isApplyingSetupOrigin = true
                        self.tailnetOrigin = origin
                        self.isApplyingSetupOrigin = false
                    }
                    self.tailnetSetupState = .configured
                case .failure(let error)?:
                    self.tailnetSetupState = .failed(error)
                case nil:
                    self.tailnetSetupState = .unchecked
                }
            }
            guard self.tailnetSetupTaskID == taskID else { return }
            self.tailnetSetupTask = nil
            self.tailnetSetupTaskID = nil
            self.startPendingTailnetSetupIfReady()
        }
    }

    /// Starts the work that only gateway clients need: task alerts and the
    /// metadata of auxiliary panels. Conversation tracking starts separately,
    /// because an in-app subscriber can need it while the gateway is off.
    private func beginGatewayObservation() {
        guard gatewayObservationCancellables.isEmpty else { return }
        startTaskAlertLoop()
        panelMetadataCache.start()
        store.$state.combineLatest(store.$recentRightPanelItems)
            .sink { [weak self] state, recentItems in
                guard let self, self.isEnabled else { return }
                self.panelMetadataCache.updateInputs(Self.panelMetadataInputs(
                    state: state, recentItems: recentItems, scratchpadDirectory: self.previewScratchpadDirectory
                ))
            }
            .store(in: &gatewayObservationCancellables)
    }

    private func endGatewayObservation() {
        taskAlertLoop?.cancel()
        taskAlertLoop = nil
        taskAlerts.reset()
        panelMetadataPollTask?.cancel()
        panelMetadataPollTask = nil
        panelMetadataCache.stop()
        gatewayObservationCancellables.removeAll()
        taskBoardBroadcastTask?.cancel()
        taskBoardBroadcastTask = nil
        lastBroadcastTaskBoard = nil
        writeControllableSessions = []
        loggedPresentationStateByConversationID.removeAll()
    }

    private func beginConversationTracking() {
        guard storeActionObserverToken == nil, conversationTrackingCancellables.isEmpty else { return }
        conversationTrackingGeneration &+= 1
        let generation = conversationTrackingGeneration

        // Observe local keyboard/paste input to invalidate open remote epochs.
        terminalRuntimeRegistry.localInputObserver = { [weak self] panelID, kind in
            guard let self, self.conversationTrackingGeneration == generation else { return true }
            return self.noteLocalInput(panelID: panelID, kind: kind)
        }

        sessionRuntimeStore.$sessionRegistry
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self,
                      self.isTrackingConversations,
                      self.conversationTrackingGeneration == generation else { return }
                self.syncConversations()
            }
            .store(in: &conversationTrackingCancellables)

        sessionRuntimeStore.providerConversationRevisions
            .sink { [weak self] _ in
                guard let self,
                      self.isTrackingConversations,
                      self.conversationTrackingGeneration == generation else { return }
                self.syncConversations()
            }
            .store(in: &conversationTrackingCancellables)

        // Chip colors live outside AppState, so the inventory diff below never
        // sees a color-only change. The broadcast is deferred, so it reads the
        // store after this willSet publication lands.
        annotationStyleStore.$colorTokensByKey
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self,
                      self.isEnabled,
                      self.conversationTrackingGeneration == generation else { return }
                self.scheduleSessionListBroadcast()
            }
            .store(in: &conversationTrackingCancellables)

        // Task records, pull request answers and merges change a task's
        // stage without a session or workspace change. The board publishes
        // before it changes, so it is read after a yield.
        taskBoard?.objectWillChange
            .sink { [weak self] _ in
                guard let self,
                      self.isEnabled,
                      self.conversationTrackingGeneration == generation else { return }
                self.scheduleTaskBoardBroadcast()
            }
            .store(in: &conversationTrackingCancellables)
        // A pull request answer from GitHub, such as a close, can change
        // which task spaces take a done mark without touching AppState.
        sessionRuntimeStore.taskCoordinator?.board?.pullRequests?.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self,
                      self.isEnabled,
                      self.conversationTrackingGeneration == generation,
                      self.doneMarkRefusals() != self.publishedDoneMarkRefusals else { return }
                self.scheduleSessionListBroadcast()
            }
            .store(in: &conversationTrackingCancellables)

        // Resume-record and conversation-identity changes mutate panel state
        // without touching the session registry; without this observer a
        // rollout-path change would never restart the transcript tailer.
        storeActionObserverToken = store.addActionAppliedObserver { [weak self] action, previousState, nextState in
            guard let self,
                  self.isTrackingConversations,
                  self.conversationTrackingGeneration == generation else { return }
            // Passing the claimed colors skips deriving a fallback for every
            // key on every action; color changes have their own trigger.
            let colors = self.annotationStyleStore.colorTokensByKey
            // The inventory names a spawner by conversation, which needs the
            // live session map, so this comparison cannot see a change of
            // spawner alone. Only a parent change makes one.
            var inventoryChanged = false
            if case .setWorkspaceParent = action {
                inventoryChanged = true
            }
            // Only gateway clients get the workspace inventory.
            if self.isEnabled,
               inventoryChanged
                || Self.workspaceInventory(state: previousState, annotationColorTokens: colors)
                != Self.workspaceInventory(state: nextState, annotationColorTokens: colors) {
                self.scheduleSessionListBroadcast()
            }
            // Auxiliary-panel inventory cannot detect a rename on a terminal-only
            // tab. Compare placement values so moves, resets and focus-derived
            // title changes publish even when no provider activity occurs.
            let activePanels = Set(self.sessionRuntimeStore.sessionRegistry.activeSessionIDByPanelID.keys)
            if Self.conversationPlacements(in: previousState, activePanels: activePanels)
                != Self.conversationPlacements(in: nextState, activePanels: activePanels) {
                self.scheduleSessionListBroadcast()
            }
            switch action {
            case .updateScratchpadPanelState, .moveTaskScratchpads:
                // A link can change independently of title or document revision.
                self.scheduleSessionListBroadcast()
            case .updateTerminalPanelResumeRecord, .updateTerminalPanelRemoteConversationID:
                self.syncConversations()
            case .focusPanel(let workspaceID, let panelID),
                 .markPanelNotificationsRead(let workspaceID, let panelID),
                 .recordDesktopNotification(let workspaceID, let panelID?, _):
                guard Self.panelIsUnread(
                    workspaceID: workspaceID,
                    panelID: panelID,
                    state: previousState
                ) != Self.panelIsUnread(
                    workspaceID: workspaceID,
                    panelID: panelID,
                    state: nextState
                ) else {
                    return
                }
                self.scheduleSessionListBroadcast()
            default:
                break
            }
        }
    }

    /// The gateway stopped. With no in-app subscriber all tracking ends. With
    /// one, tracking narrows to the subscribed panels: the sync drops every
    /// other conversation, and no device can receive what it queued.
    private func endOrNarrowConversationTracking() {
        guard isTrackingConversations else {
            endConversationTracking()
            return
        }
        dropQueuedSends(where: { entry, _ in
            if case .device = entry.origin { return true }
            return false
        }, outcome: "gateway_stopped")
        syncConversations()
    }

    private func endConversationTracking() {
        conversationTrackingCancellables.removeAll()
        if let storeActionObserverToken {
            store.removeActionAppliedObserver(storeActionObserverToken)
            self.storeActionObserverToken = nil
        }
        terminalRuntimeRegistry.localInputObserver = nil
        localDraftEpochBroadcastTask?.cancel()
        localDraftEpochBroadcastTask = nil

        let trackedConversationIDs = Set(tailersByConversationID.keys)
            .union(activeSessionIDByConversationID.keys)
            .union(panelIDByConversationID.keys)
            .union(pendingSendCorrelator.conversationIDs)
            .union(sendQueue.conversationIDs)
            .union(projectionStore.registeredConversationIDs)
        for conversationID in trackedConversationIDs {
            removeConversationState(conversationID)
        }
        tailersByConversationID.removeAll()
        conversationIDsAwaitingReplayResnapshot.removeAll()
        activeSessionIDByConversationID.removeAll()
        panelIDByConversationID.removeAll()
        conversationIDByPanelID.removeAll()
        providerFeedIdentityByConversationID.removeAll()
        providerFeedLastFingerprintByConversationID.removeAll()
        bootstrappedPromptAuthorityByConversationID.removeAll()
        for work in promptStabilizationWorkByConversationID.values {
            work.task.cancel()
        }
        promptStabilizationWorkByConversationID.removeAll()
        for work in pendingSendConfirmationWork.values {
            work.task.cancel()
        }
        pendingSendConfirmationWork.removeAll()
        pendingSendCorrelator = RemotePendingSendCorrelator()
        coordinator = RemoteInputCoordinator()
    }

    // MARK: - Pairing and devices

    func issuePairingCode() {
        guard isReady else { return }
        let code = deviceStore.issuePairingCode(at: Date())
        currentPairingCode = code
        auditLog.record(RemoteAccessAuditEntry(at: Date(), action: .pairingCodeIssued))
    }

    func invalidatePairingCode() {
        deviceStore.invalidatePairingCode()
        currentPairingCode = nil
    }

    func issueNativePairingOffer(at date: Date = Date()) {
        guard isReady, tailnetSetupState.permitsPairing else { return }
        guard let gatewayURL = publicGatewayURL else {
            currentNativePairingOffer = nil
            currentNativePairingQRCode = nil
            nativePairingError = "Enter the HTTPS Tailscale Serve origin before pairing the native app."
            return
        }
        let offer: RemoteNativePairingOffer
        let encodedPayload: String
        do {
            offer = try deviceStore.issueNativePairingOffer(gatewayURL: gatewayURL, at: date)
            encodedPayload = try offer.qrPayload.encodedString()
        } catch {
            currentNativePairingOffer = nil
            currentNativePairingQRCode = nil
            nativePairingError = "The pairing offer could not be created. Check the Tailscale Serve origin."
            return
        }
        guard Data(encodedPayload.utf8).count <= RemoteNativePairingQRPayload.maximumEncodedByteCount else {
            deviceStore.cancelNativePairingOffer()
            currentNativePairingOffer = nil
            currentNativePairingQRCode = nil
            nativePairingError = "The pairing QR could not be created. Check the Tailscale Serve origin."
            return
        }
        guard let qrCode = RemoteAccessPairingQRCode.image(payload: encodedPayload) else {
            deviceStore.cancelNativePairingOffer()
            currentNativePairingOffer = nil
            currentNativePairingQRCode = nil
            nativePairingError = "The pairing QR could not be created. Try issuing a new offer."
            return
        }
        currentNativePairingOffer = offer
        currentNativePairingQRCode = qrCode
        nativePairingError = nil
    }

    func cancelNativePairingOffer() {
        deviceStore.cancelNativePairingOffer()
        currentNativePairingOffer = nil
        currentNativePairingQRCode = nil
        nativePairingError = nil
    }

    func refreshNativePairingOffer(at date: Date = Date()) {
        guard isReady else {
            currentNativePairingOffer = nil
            currentNativePairingQRCode = nil
            return
        }
        guard let offer = deviceStore.activeNativePairingOffer(at: date),
              let payload = try? offer.qrPayload.encodedString(),
              let qrCode = RemoteAccessPairingQRCode.image(payload: payload) else {
            currentNativePairingOffer = nil
            currentNativePairingQRCode = nil
            return
        }
        currentNativePairingOffer = offer
        currentNativePairingQRCode = qrCode
        nativePairingError = nil
    }

    func refreshDevices() {
        devices = deviceStore.devices
    }

    func revokeDevice(_ deviceID: UUID) {
        do {
            let didRevoke = try deviceStore.revokeDevice(deviceID, at: Date())
            // Sweep even when the durable record was already revoked. A retry
            // must still close any connection that survived an earlier app
            // interruption or best-effort transport teardown.
            server.disconnectWebSockets(for: deviceID)
            guard didRevoke else {
                deviceManagementError = nil
                return
            }
            auditLog.record(RemoteAccessAuditEntry(at: Date(), action: .deviceRevoked, deviceID: deviceID))
            deviceManagementError = nil
            refreshDevices()
            retryPushCleanup()
        } catch {
            reportDeviceManagementFailure("Could not revoke the device", error: error)
        }
    }

    func revokeAllDevices() {
        do {
            try deviceStore.revokeAllDevices(at: Date())
            server.disconnectAllWebSockets()
            auditLog.record(RemoteAccessAuditEntry(at: Date(), action: .allDevicesRevoked))
            currentPairingCode = nil
            currentNativePairingOffer = nil
            currentNativePairingQRCode = nil
            nativePairingError = nil
            deviceManagementError = nil
            refreshDevices()
            retryPushCleanup()
        } catch {
            reportDeviceManagementFailure("Could not revoke paired devices", error: error)
        }
    }

    func recentAuditEntries(limit: Int = 50) -> [RemoteAccessAuditEntry] {
        auditLog.recentEntries(limit: limit)
    }

    // MARK: - Native notification delivery

    private func sendPushNotification(for event: ManagedSessionActionableEvent) {
        guard isEnabled, let pushConfiguration,
              ProviderTranscriptSupport.isManagedProvider(event.agent),
              pushTasksByEventID[event.eventID] == nil else { return }
        let registrations = deviceStore.eligiblePushRegistrations(configuration: pushConfiguration)
        guard !registrations.isEmpty,
              sessionRuntimeStore.sessionRegistry.activeSessionIDByPanelID[event.panelID] == event.sessionID,
              let record = sessionRuntimeStore.sessionRegistry.sessionsByID[event.sessionID], record.isActive, record.agent == event.agent,
              let workspace = store.state.workspacesByID.values.first(where: { $0.allPanelsByID[event.panelID] != nil }),
              case .terminal(let terminal) = workspace.allPanelsByID[event.panelID] else { return }
        // SessionRuntimeStore has already accepted and deduplicated the event.
        // Drop it now while the Mac is in use; becoming idle must not replay it.
        guard pushMacPresence().allowsPush else { return }
        if terminal.remoteConversationID == nil {
            guard store.send(.updateTerminalPanelRemoteConversationID(panelID: event.panelID, remoteConversationID: RemoteConversationID())) else { return }
        }
        guard let candidate = scanConversationCandidates(mintingIDs: false).first(where: {
                  $0.panelID == event.panelID
                      && $0.activeSessionID == event.sessionID && $0.provider == event.agent
              }) else { return }
        // The event precedes the debounced projection. Capture durable routing
        // and the current sidebar title now, while its session still matches.
        let status: RemotePushSessionStatus
        switch event.kind {
        case .turnComplete: status = .ready
        case .needsApproval: status = .needsApproval
        }
        let notification = RemotePushSessionNotification(
            eventID: event.eventID,
            conversationID: candidate.conversationID,
            sessionTitle: candidate.title,
            status: status
        )
        // A finished turn in a task space waits briefly: when its task then
        // needs the user, the task alert replaces this one. An approval puts
        // the task in Needs you for a reason without a task alert, so it
        // goes out at once.
        if event.kind == .turnComplete, let taskID = taskID(ofTaskSpace: workspace.id) {
            taskAlerts.hold(notification, taskID: taskID)
            return
        }
        startPushDelivery(eventID: notification.eventID, configuration: pushConfiguration) { [weak self] registration in
            await self?.deliverPushNotification(notification, to: registration, configuration: pushConfiguration)
        }
    }

    /// Sends one event to each eligible phone, four at a time.
    private func startPushDelivery(
        eventID: UUID,
        configuration: RemotePushConfiguration,
        deliver: @escaping @MainActor @Sendable (RemoteDevicePushRegistration) async -> Void
    ) {
        guard pushTasksByEventID[eventID] == nil else { return }
        guard pushTasksByEventID.count < 8 else {
            ToasttyLog.warning("Notification event dropped because delivery is busy", category: .automation)
            return
        }
        let registrations = deviceStore.eligiblePushRegistrations(configuration: configuration)
        guard !registrations.isEmpty else { return }
        pushTasksByEventID[eventID] = Task { [weak self] in
            guard let self else { return }
            defer { self.pushTasksByEventID.removeValue(forKey: eventID) }
            await withTaskGroup(of: Void.self) { group in
                for (index, registration) in registrations.enumerated() {
                    guard !Task.isCancelled else { group.cancelAll(); break }
                    if index >= 4 { await group.next() }
                    group.addTask { await deliver(registration) }
                }
            }
        }
    }

    private func deliverPushNotification(
        _ notification: RemotePushSessionNotification,
        to registration: RemoteDevicePushRegistration,
        configuration: RemotePushConfiguration
    ) async {
        guard !Task.isCancelled, isEnabled,
              deviceStore.eligiblePushRegistrations(configuration: configuration).contains(registration) else { return }
        if await pushRelay.send(notification, to: registration) == .registrationUnavailable {
            clearPushRegistration(registration)
        }
    }

    private func deliverTaskAlert(
        _ alert: RemoteTaskAlerts.TaskAlert,
        to registration: RemoteDevicePushRegistration,
        configuration: RemotePushConfiguration
    ) async {
        guard !Task.isCancelled, isEnabled,
              deviceStore.eligiblePushRegistrations(configuration: configuration).contains(registration) else { return }
        switch await pushRelay.send(alert.notification, to: registration) {
        case .registrationUnavailable:
            clearPushRegistration(registration)
        case .unsupportedAlert:
            // A relay deployed before production alerts refuses them
            // without sending anything. Send the task's normal alert in
            // place of one, also while the Mac is in use.
            if let fallback = alert.fallback {
                ToasttyLog.info("Notification relay refused a production alert; sending the task alert", category: .automation)
                await deliverTaskAlert(
                    RemoteTaskAlerts.TaskAlert(notification: fallback, replaced: alert.replaced),
                    to: registration, configuration: configuration
                )
                return
            }
            // A relay deployed before task alerts refuses them without
            // sending anything. Send the session alerts this one replaced,
            // as the Mac did before task alerts.
            ToasttyLog.info("Notification relay refused a task alert; sending its session alert", category: .automation, metadata: [
                "replaced_count": String(alert.replaced.count),
            ])
            for notification in alert.replaced {
                await deliverPushNotification(notification, to: registration, configuration: configuration)
            }
        case .accepted, .dropped:
            break
        }
    }

    private func clearPushRegistration(_ registration: RemoteDevicePushRegistration) {
        do {
            try deviceStore.clearPushRegistration(matching: registration)
            retryPushCleanup()
        } catch {
            ToasttyLog.error("Failed to save notification grant removal", category: .automation)
        }
    }

    // MARK: - Task alerts

    /// The task whose task space this workspace is, while the task system
    /// is on.
    private func taskID(ofTaskSpace workspaceID: UUID) -> UUID? {
        guard let taskBoard, taskBoard.isEnabled else { return nil }
        return taskBoard.coordinator?.records.record(taskSpaceWorkspaceID: workspaceID)?.id
    }

    private func startTaskAlertLoop() {
        guard taskAlertLoop == nil, pushConfiguration != nil, taskBoard != nil,
              let interval = taskAlerts.timing.passInterval else { return }
        taskAlertLoop = Task { [weak self] in
            while Task.isCancelled == false {
                try? await Task.sleep(for: interval)
                guard Task.isCancelled == false else { return }
                self?.runTaskAlertPass()
            }
        }
    }

    /// One sample of the task board: sends the task alerts it finds and the
    /// held session alerts that no task alert replaced. Internal so tests
    /// can drive passes without the timer.
    func runTaskAlertPass() {
        guard isEnabled, let pushConfiguration, let taskBoard, taskBoard.isEnabled,
              deviceStore.eligiblePushRegistrations(configuration: pushConfiguration).isEmpty == false else {
            // Start again from the current stages once a phone can receive.
            taskAlerts.reset()
            return
        }
        let pullRequests = taskBoard.pullRequests
        let deliveries = taskAlerts.pass(
            items: taskBoard.items(),
            isAwaitingPullRequest: { item in item.pullRequest.map { pullRequests?.isRefreshing($0) == true } ?? false },
            conversationID: { [weak self] item in self?.taskConversationID(item) }
        )
        // As for session alerts: drop alerts while the Mac is in use. A held
        // alert whose user came back to the Mac during the hold goes too. A
        // production alert goes out also while the Mac is in use: an outage
        // must reach the phone at once.
        guard deliveries.isEmpty == false else { return }
        let allowsPush = pushMacPresence().allowsPush
        for delivery in deliveries where allowsPush || delivery.goesOutWhileMacInUse {
            switch delivery {
            case .session(let notification):
                startPushDelivery(eventID: notification.eventID, configuration: pushConfiguration) { [weak self] registration in
                    await self?.deliverPushNotification(notification, to: registration, configuration: pushConfiguration)
                }
            case .task(let alert):
                startPushDelivery(eventID: alert.notification.eventID, configuration: pushConfiguration) { [weak self] registration in
                    await self?.deliverTaskAlert(alert, to: registration, configuration: pushConfiguration)
                }
            }
        }
    }

    /// The conversation of the task's own agent, which a task alert opens.
    private func taskConversationID(_ item: TaskBoardItem) -> RemoteConversationID? {
        guard let record = item.record,
              let session = taskBoard?.coordinator?.liveAgentSession(of: record) else { return nil }
        return scanConversationCandidates(mintingIDs: false).first { $0.panelID == session.panelID }?.conversationID
    }

    private func retryPushCleanup() {
        guard pushCleanupTask == nil else {
            pushCleanupRequestedWhileRunning = true
            return
        }
        let pending = deviceStore.pendingPushCleanup
        guard !pending.isEmpty else { return }
        let start = nextPushCleanupIndex % pending.count
        let count = min(16, pending.count)
        let registrations = (0..<count).map { pending[(start + $0) % pending.count] }
        // Keep the unwrapped boundary so records appended during this batch
        // are first in the next batch, rather than restarting a full prefix.
        nextPushCleanupIndex = start + count
        pushCleanupTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.pushCleanupTask = nil
                if self.pushCleanupRequestedWhileRunning {
                    self.pushCleanupRequestedWhileRunning = false
                    self.retryPushCleanup()
                }
            }
            for registration in registrations {
                guard !Task.isCancelled else { return }
                if await self.pushRelay.revoke(registration) {
                    do { try self.deviceStore.completePushCleanup(registration) }
                    catch { ToasttyLog.error("Failed to save notification cleanup", category: .automation) }
                }
            }
        }
    }

    // MARK: - Facade surface (main-actor entry points for the bridge)

    func facadeSessionList(at date: Date) -> RemoteSessionListSnapshot {
        refreshPanelMetadata()
        return makeSessionList(at: date)
    }

    private func makeSessionList(at date: Date) -> RemoteSessionListSnapshot {
        let conversations = buildConversationSummaries()
        let associations = Self.scratchpadConversationAssociations(
            state: store.state, registry: sessionRuntimeStore.sessionRegistry,
            conversations: conversations)
        let refusals = doneMarkRefusals()
        let taskItems = enabledTaskItems()
        return RemoteSessionListSnapshot(
            projectionRunID: projectionStore.runID,
            conversations: conversations,
            generatedAt: date,
            workspaces: Self.workspaceInventory(
                state: store.state, metadata: panelMetadataCache.metadata, associations: associations,
                annotationColorTokens: annotationStyleStore.colorTokensByKey,
                conversationIDsBySessionID: Self.conversationIDsBySessionID(
                    activeSessionIDByConversationID, listed: conversations),
                liveConversationIDsByPanelID: Dictionary(
                    conversations.compactMap { conversation in
                        guard activeSessionIDByConversationID[conversation.conversationID] != nil else { return nil }
                        return conversation.placement.panelID.map { ($0, conversation.conversationID) }
                    },
                    uniquingKeysWith: { first, _ in first }
                ),
                acceptsDoneMark: { refusals.contains($0) == false },
                coordinatorChatRead: coordinatorChatReadThrough?.point,
                coordinatorQuietDigestsRevision: coordinatorQuietDigestKeys.map {
                    RemoteCoordinatorQuietDigests.revision(of: $0())
                },
                coordinatorQueueRevision: coordinatorQueueRevision(),
                coordinatorCardMessagesRevision: taskItems.flatMap { coordinatorCardMessages(items: $0) }?.revision),
            tasks: taskItems.map { makeTaskBoard(items: $0) }
        )
    }

    /// The task spaces whose done checkbox clients hide; see
    /// `TaskBoardItem.acceptsDoneMark`.
    private func doneMarkRefusals() -> Set<UUID> {
        Set(store.state.subspaceParentIDsByWorkspaceID().keys.filter {
            sessionRuntimeStore.taskSpaceAcceptsDoneMark(workspaceID: $0) == false
        })
    }

    /// The tasks, or `nil` without the task system.
    private func enabledTaskItems() -> [TaskBoardItem]? {
        guard let taskBoard, taskBoard.isEnabled else { return nil }
        return taskBoard.items()
    }

    private func makeTaskBoard(items: [TaskBoardItem]) -> RemoteTaskBoard {
        var board = RemoteTaskBoardProjection.board(items: items, context: taskProjectionContext())
        board.finishedTasksRevision = finishedTasks(items: items).revision
        return board
    }

    /// The recent Done and archived tasks that a device reads for the chips
    /// of links to them, as the board's revision names them. Without the
    /// task system there are none.
    func currentFinishedTasks() -> RemoteFinishedTasks {
        enabledTaskItems().map { finishedTasks(items: $0) } ?? RemoteFinishedTasks(tasks: [])
    }

    /// The coordinator's messages with cards that can still wait, for a
    /// device's rows of cards, as the coordinator's workspace names their
    /// revision.
    func currentCoordinatorCardMessages() -> RemoteCoordinatorCardMessages? {
        enabledTaskItems().flatMap { coordinatorCardMessages(items: $0) }
    }

    /// `nil` without a coordinator, and until Toastty has its whole
    /// conversation: the list would be only a part of it, and a device keeps
    /// the one that it has.
    private func coordinatorCardMessages(items: [TaskBoardItem]) -> RemoteCoordinatorCardMessages? {
        guard let conversationID = store.state.coordinator?.panelID.flatMap({ conversationIDByPanelID[$0] }),
              hasWholeConversation(conversationID),
              let projector = projectionStore.projectorState(for: conversationID) else { return nil }
        let unfinished = items.compactMap { item in
            CoordinatorMessageCardHost.isFinished(item) ? nil : item.record?.id
        }
        let messages = coordinatorCardMessageIndex.messages(
            in: projectionStore.cardMessages(for: conversationID), unfinishedTaskIDs: Set(unfinished),
            waitingMessages: coordinatorWaitingMessages(conversationID: conversationID)
        )
        return RemoteCoordinatorCardMessages(
            conversationID: conversationID,
            projectionRunID: projectionStore.runID,
            projectionGeneration: projector.generation,
            events: messages.events,
            repliedCardIDs: messages.repliedCardIDs
        )
    }

    /// The coordinator's messages that the conversation does not show yet,
    /// as Toastty types them: those that wait in either queue, and the
    /// replies that Toastty typed a moment ago. A reply among them ends its
    /// card's wait on a device too.
    private func coordinatorWaitingMessages(conversationID: RemoteConversationID) -> [String] {
        var waiting = coordinatorQueueController.map { ($0.pausedEntries + $0.queuedEntries).map(\.text) } ?? []
        waiting += sendQueue.entries(for: conversationID).map(\.queuedMessage.text)
        return waiting + coordinatorTypedRepliesNow()
    }

    /// The replies that Toastty typed into the coordinator a moment ago,
    /// from its controller's queue or a device: between the queue and the
    /// conversation, their cards do not wait.
    fileprivate func coordinatorTypedRepliesNow() -> [String] {
        let now = Date()
        return coordinatorTypedReplies.filter { now.timeIntervalSince($0.typedAt) <= Self.typedReplyTime }.map(\.text)
    }

    private func noteCoordinatorTyped(_ entry: CoordinatorController.TypedEntry) {
        noteCoordinatorTypedReply(entry.text)
    }

    private func noteCoordinatorTypedReply(_ text: String) {
        guard text.hasPrefix(CoordinatorMessageHeader.replyPrefix) else { return }
        let now = Date()
        coordinatorTypedReplies.removeAll { now.timeIntervalSince($0.typedAt) > Self.typedReplyTime }
        coordinatorTypedReplies.append((text, now))
        scheduleSessionListBroadcast()
    }

    /// How long a typed reply counts by itself: the conversation shows a
    /// typed message within seconds, and then the reply counts from there.
    private static let typedReplyTime: TimeInterval = 30

    /// An agent with a transcript file has it read to the end. Another agent
    /// reports its messages itself.
    private func hasWholeConversation(_ conversationID: RemoteConversationID) -> Bool {
        guard let provider = projectionStore.projectorState(for: conversationID)?.provider else { return false }
        return ProviderTranscriptSupport.hasFileTranscript(provider) == false
            || tailersByConversationID[conversationID]?.hasReadInitialContent == true
    }

    /// The coordinator's messages with cards changed, or its transcript is
    /// read: the session list names their revision.
    private func coordinatorCardMessagesChanged(in conversationID: RemoteConversationID) {
        guard isEnabled, let panelID = panelIDByConversationID[conversationID],
              panelID == store.state.coordinator?.panelID,
              hasWholeConversation(conversationID) else { return }
        scheduleSessionListBroadcast()
    }

    private func finishedTasks(items: [TaskBoardItem]) -> RemoteFinishedTasks {
        let tasks = RemoteTaskBoardProjection.finishedTasks(items)
        if let lastFinishedTasks, lastFinishedTasks.tasks == tasks { return lastFinishedTasks }
        let finished = RemoteFinishedTasks(tasks: tasks)
        lastFinishedTasks = finished
        return finished
    }

    private func taskProjectionContext() -> RemoteTaskBoardProjection.Context {
        RemoteTaskBoardProjection.Context(
            state: store.state,
            mergeRequest: { [sessionRuntimeStore] workspaceID in sessionRuntimeStore.workspaceMergeRequests[workspaceID] },
            isMergeStarting: { [weak coordinator = taskBoard?.coordinator] in coordinator?.isMergeStarting(taskID: $0) ?? false }
        )
    }

    /// The task as the snapshot would show it now, with the item it comes
    /// from, so an action is checked against the Mac's current list.
    func currentTask(id taskID: UUID) -> (item: TaskBoardItem, summary: RemoteTaskSummary)? {
        guard let taskBoard, taskBoard.isEnabled else { return nil }
        let items = taskBoard.items()
        guard let item = items.first(where: { $0.id == .task(taskID) }) else { return nil }
        return (item, RemoteTaskBoardProjection.summary(
            item,
            context: taskProjectionContext(),
            family: RemoteTaskBoardProjection.Family(items: items)
        ))
    }

    /// Maps each managed session to its conversation, limited to the
    /// conversations this snapshot lists, so a subspace never names a spawner
    /// the client cannot open.
    static func conversationIDsBySessionID(
        _ activeSessionIDByConversationID: [RemoteConversationID: String],
        listed conversations: [RemoteConversationSummary]
    ) -> [String: RemoteConversationID] {
        var result: [String: RemoteConversationID] = [:]
        for conversation in conversations {
            if let sessionID = activeSessionIDByConversationID[conversation.conversationID] {
                result[sessionID] = conversation.conversationID
            }
        }
        return result
    }

    /// Keys missing from `annotationColorTokens` resolve to the style store's
    /// deterministic fallback, as the sidebar does.
    static func workspaceInventory(
        state: AppState, metadata: [UUID: RemotePanelMetadataCache.Metadata] = [:],
        associations: [UUID: RemoteConversationID] = [:],
        annotationColorTokens: [String: AnnotationColorToken] = [:],
        conversationIDsBySessionID: [String: RemoteConversationID] = [:],
        liveConversationIDsByPanelID: [UUID: RemoteConversationID] = [:],
        acceptsDoneMark: (UUID) -> Bool = { _ in true },
        coordinatorChatRead: RemoteCoordinatorChatReadPoint? = nil,
        coordinatorQuietDigestsRevision: String? = nil,
        coordinatorQueueRevision: String? = nil,
        coordinatorCardMessagesRevision: String? = nil
    ) -> [RemoteWorkspaceSummary] {
        let parentIDs = state.subspaceParentIDsByWorkspaceID()
        // The coordinator's own session, by its panel, while its agent runs:
        // other agents can run in the same workspace, and a listed
        // transcript outlives the agent.
        let coordinator = state.coordinator
        let coordinatorConversationID = coordinator?.panelID.flatMap { liveConversationIDsByPanelID[$0] }
        var ids: [UUID] = []
        var seen: Set<UUID> = []
        for window in state.windows {
            for id in window.workspaceIDs where state.workspacesByID[id] != nil {
                if seen.insert(id).inserted { ids.append(id) }
            }
        }
        for id in state.workspacesByID.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            if seen.insert(id).inserted { ids.append(id) }
        }
        return ids.compactMap { id in
            guard let workspace = state.workspacesByID[id] else { return nil }
            let panels = workspace.orderedTabs.flatMap { tab in
                tab.rightAuxPanel.orderedTabs.compactMap { auxiliary -> RemoteWorkspacePanel? in
                    guard case .web(let web) = auxiliary.panelState,
                          metadata[auxiliary.panelID]?.isConfirmedMissing != true else { return nil }
                    return RemoteWorkspacePanel(
                        panelID: auxiliary.panelID,
                        auxiliaryTabID: auxiliary.id,
                        workspaceTabID: tab.id,
                        workspaceTabTitle: tab.displayTitle,
                        kind: web.definition.rawValue,
                        title: web.title,
                        revision: web.scratchpad?.revision,
                        filePath: Self.localPreviewPath(web),
                        url: (web.currentURL ?? web.initialURL).flatMap(URL.init(string:)),
                        updatedAt: metadata[auxiliary.panelID]?.updatedAt,
                        associatedConversationID: web.definition == .scratchpad
                            ? associations[auxiliary.panelID] : nil
                    )
                }
            }
            let annotations = workspace.annotations
                .sorted { $0.key < $1.key }
                .map { key, annotation in
                    let token = annotationColorTokens[key]
                        ?? AnnotationStyleStore.fallbackColorToken(forKey: key)
                    return RemoteWorkspaceAnnotation(
                        key: key,
                        text: annotation.text,
                        // Persisted layouts are user-editable; send only a link the
                        // sidebar itself would open.
                        url: annotation.url
                            .flatMap(WorkspaceAnnotation.validatedURLString)
                            .flatMap(URL.init(string:)),
                        color: WorkspaceAnnotationChipPalette.hexString(token.baseHexValue)
                    )
                }
            // A spawner and a done mark mean something only for a nested
            // workspace, so they travel with a valid parent link.
            let parentID = parentIDs[id]
            return RemoteWorkspaceSummary(
                id: id, title: workspace.title, panels: panels, annotations: annotations,
                parentWorkspaceID: parentID,
                spawningConversationID: parentID == nil
                    ? nil : workspace.spawningSessionID.flatMap { conversationIDsBySessionID[$0] },
                primaryAnnotationKey: workspace.primaryAnnotationKey
                    .flatMap { workspace.annotations[$0] == nil ? nil : $0 },
                doneAt: parentID == nil ? nil : workspace.doneAt,
                acceptsDoneMark: parentID == nil || acceptsDoneMark(id),
                isCoordinator: workspace.isCoordinator,
                coordinatorConversationID: workspace.isCoordinator && coordinator?.workspaceID == id
                    ? coordinatorConversationID : nil,
                coordinatorChatRead: workspace.isCoordinator && coordinator?.workspaceID == id
                    ? coordinatorChatRead : nil,
                coordinatorQuietDigestsRevision: workspace.isCoordinator && coordinator?.workspaceID == id
                    ? coordinatorQuietDigestsRevision : nil,
                coordinatorQueueRevision: workspace.isCoordinator && coordinator?.workspaceID == id
                    ? coordinatorQueueRevision : nil,
                coordinatorCardMessagesRevision: workspace.isCoordinator && coordinator?.workspaceID == id
                    ? coordinatorCardMessagesRevision : nil)
        }
    }

    static func scratchpadConversationAssociations(
        state: AppState, registry: SessionRegistry,
        conversations: [RemoteConversationSummary]
    ) -> [UUID: RemoteConversationID] {
        var conversationBySessionID: [String: RemoteConversationSummary] = [:]
        for conversation in conversations {
            guard let panelID = conversation.placement.panelID,
                  let workspaceID = conversation.placement.workspaceID,
                  case .terminal(let terminal)? = state.workspacesByID[workspaceID]?.panelState(for: panelID),
                  terminal.remoteConversationID == conversation.conversationID,
                  let session = registry.activeSession(for: panelID),
                  session.agent == conversation.provider else { continue }
            conversationBySessionID[session.sessionID] = conversation
        }
        var associations: [UUID: RemoteConversationID] = [:]
        for workspace in state.workspacesByID.values {
            for tab in workspace.orderedTabs {
                for panel in tab.rightAuxPanel.orderedTabs {
                    guard case .web(let web) = panel.panelState,
                          web.definition == .scratchpad,
                          let link = web.scratchpad?.sessionLink,
                          let conversation = conversationBySessionID[link.sessionID],
                          conversation.provider == link.agent else { continue }
                    // Session IDs name exact live bindings. A reused source
                    // panel or a saved title never establishes an association.
                    associations[panel.panelID] = conversation.conversationID
                }
            }
        }
        return associations
    }

    static func panelMetadataInputs(
        state: AppState, recentItems: [RecentRightPanelItem], scratchpadDirectory: URL
    ) -> [UUID: RemotePanelMetadataCache.Input] {
        let recentDates = recentItems.reduce(into: [RecentRightPanelItemID: Date]()) { result, item in
            result[item.id] = max(result[item.id] ?? .distantPast, item.updatedAt)
        }
        var inputs: [UUID: RemotePanelMetadataCache.Input] = [:]
        for workspace in state.workspacesByID.values {
            for tab in workspace.orderedTabs {
                for panel in tab.rightAuxPanel.orderedTabs {
                    guard case .web(let web) = panel.panelState else { continue }
                    let source: RemotePanelMetadataSource?
                    let recentID: RecentRightPanelItemID?
                    if let path = Self.localPreviewPath(web) {
                        source = .init(path: path, kind: .localFile)
                        recentID = web.definition == .localDocument
                            ? .localDocument(path: path)
                            : AppStore.normalizedBrowserRecentURL(web.restorableURL).map { .browser(url: $0) }
                    } else if let scratchpad = web.scratchpad, web.definition == .scratchpad {
                        source = .init(path: scratchpadDirectory.appendingPathComponent(
                            scratchpad.documentID.uuidString + ".json").path,
                            kind: .scratchpad(revision: scratchpad.revision))
                        recentID = .scratchpad(documentID: scratchpad.documentID)
                    } else {
                        source = nil
                        recentID = AppStore.normalizedBrowserRecentURL(web.restorableURL).map { .browser(url: $0) }
                    }
                    inputs[panel.panelID] = .init(source: source, recentActivityAt: recentID.flatMap { recentDates[$0] })
                }
            }
        }
        return inputs
    }

    private func refreshPanelMetadata() {
        guard isEnabled else { return }
        panelMetadataCache.updateInputs(Self.panelMetadataInputs(
            state: store.state, recentItems: store.recentRightPanelItems,
            scratchpadDirectory: previewScratchpadDirectory
        ))
        panelMetadataCache.requestRefresh()
    }

    private func updatePanelMetadataPolling() {
        guard isEnabled, connectedNativeClientCount > 0 else {
            panelMetadataPollTask?.cancel()
            panelMetadataPollTask = nil
            return
        }
        refreshPanelMetadata()
        guard panelMetadataPollTask == nil else { return }
        panelMetadataPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, self.isEnabled, self.connectedNativeClientCount > 0 else { return }
                self.refreshPanelMetadata()
            }
        }
    }

    private static func localPreviewPath(_ web: WebPanelState) -> String? {
        if web.definition == .localDocument { return web.localDocument?.filePath }
        if web.definition == .browser,
           let rawURL = web.currentURL ?? web.initialURL,
           let url = URL(string: rawURL), url.isFileURL {
            return url.path
        }
        return nil
    }

    private func previewContext(target: RemotePreviewTarget) throws -> RemotePreviewContext {
        switch target {
        case .panel(let workspaceID, let panelID):
            guard let workspace = store.state.workspacesByID[workspaceID],
                  let panel = workspace.orderedTabs.lazy.flatMap({ $0.rightAuxPanel.orderedTabs })
                    .first(where: { $0.panelID == panelID }),
                  case .web(let web) = panel.panelState else { throw RemotePreviewError.stale }
            if let path = Self.localPreviewPath(web) {
                return .init(title: web.title, source: .file(reference: path, recordedCWD: nil,
                                                           openPaths: [path], format: web.localDocument?.format,
                                                           isTranscriptLinked: false))
            }
            if web.definition == .scratchpad, let scratchpad = web.scratchpad {
                return .init(title: web.title, source: .scratchpad(documentID: scratchpad.documentID,
                                                                  revision: scratchpad.revision,
                                                                  storeDirectory: previewScratchpadDirectory))
            }
            if web.definition == .browser,
               let rawURL = web.currentURL ?? web.initialURL, let url = URL(string: rawURL) {
                return .init(title: web.title, source: .web(url))
            }
            throw RemotePreviewError.unsupported
        case .conversationFile(let conversationID, let reference):
            guard let summary = buildConversationSummaries().first(where: { $0.conversationID == conversationID }),
                  let workspaceID = summary.placement.workspaceID,
                  let workspace = store.state.workspacesByID[workspaceID] else { throw RemotePreviewError.stale }
            let paths = workspace.orderedTabs.flatMap { tab in
                tab.rightAuxPanel.orderedTabs.compactMap { panel -> String? in
                    guard case .web(let web) = panel.panelState else { return nil }
                    return Self.localPreviewPath(web)
                }
            }
            // The grant comes from the Mac's own transcript data for this
            // conversation; the phone only names which reference it wants.
            let isLinked = projectionStore.isFileReferenceLinked(reference, in: conversationID)
            return .init(title: reference, source: .file(reference: reference, recordedCWD: summary.cwd,
                                                        openPaths: paths, format: nil,
                                                        isTranscriptLinked: isLinked))
        case .taskScratchpad(let taskID, let documentID):
            // The task's record grants the document: the phone names one of
            // the Scratchpads that the Mac lists for the task, and no other.
            guard let scratchpad = taskBoard?.coordinator?.records.record(id: taskID)?.scratchpads?
                .first(where: { $0.documentID == documentID }) else { throw RemotePreviewError.missing }
            return .init(title: scratchpad.title, source: .scratchpad(documentID: documentID, revision: nil,
                                                                      storeDirectory: previewScratchpadDirectory))
        }
    }

    private func resolvePreview(_ operation: RemoteGatewayPreviewOperation) async -> RemoteGatewayHTTPResponse {
        // The provider logs failures of the read itself, where the applied
        // grant is known. Failures around it are logged here.
        var context: RemotePreviewContext?
        var stage = RemotePreviewProvider.FailureStage.context
        do {
            let captured = try previewContext(target: operation.request.target)
            context = captured
            stage = .read
            let work = Task.detached(priority: .utility) {
                try RemotePreviewProvider.response(operation: operation, context: captured)
            }
            let response = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            try Task.checkCancellation()
            stage = .recheck
            guard try previewContext(target: operation.request.target) == captured else {
                throw RemotePreviewError.stale
            }
            return response
        } catch {
            if stage != .read, (error is CancellationError) == false {
                RemotePreviewProvider.logFailure(
                    error, stage: stage, request: operation.request, context: context)
            }
            return operation.errorResponse((error as? RemotePreviewError) ?? .missing)
        }
    }

    func facadeConversationSnapshot(for conversationID: RemoteConversationID, at date: Date) -> RemoteConversationSnapshot? {
        if let snapshot = projectionStore.conversationSnapshot(for: conversationID, at: date) {
            var snapshot = snapshot
            // The projection store has no descriptor context for placement
            // titles; overlay the registry-derived summary when available.
            if let summary = buildConversationSummaries().first(where: { $0.conversationID == conversationID }) {
                snapshot.summary = summary
            } else {
                snapshot.summary.placement.workspaceTabID = nil
                snapshot.summary.placement.workspaceTabTitle = nil
            }
            return snapshot
        }
        guard let summary = buildConversationSummaries().first(where: { $0.conversationID == conversationID }) else {
            return nil
        }
        return RemoteConversationSnapshot(summary: summary, pendingInteractions: [])
    }

    func facadeConversationEvents(
        for conversationID: RemoteConversationID,
        after cursor: ConversationEventCursor?,
        limit: Int
    ) -> ConversationEventPageOutcome {
        projectionStore.conversationEvents(for: conversationID, after: cursor, limit: limit)
    }

    func facadeConversationEvents(
        for conversationID: RemoteConversationID,
        before cursor: ConversationEventBackwardCursor?,
        limit: Int
    ) -> ConversationEventPageOutcome {
        projectionStore.conversationEvents(for: conversationID, before: cursor, limit: limit)
    }

    /// Clears the same authoritative unread state as desktop focus, but only
    /// when the phone proves it displayed the current live edge, including an
    /// authoritative empty transcript.
    /// All checks and the mutation are main-actor synchronous, preventing a
    /// new event from arriving between boundary validation and clearing.
    func acknowledgeConversationRead(
        _ request: RemoteConversationReadAcknowledgementRequest,
        device _: RemoteDeviceRecord
    ) -> RemoteConversationReadAcknowledgementResult {
        guard isReady else {
            logReadAcknowledgement(
                request,
                result: .conversationNotFound,
                reason: "service_not_ready"
            )
            return .conversationNotFound
        }
        guard let projector = projectionStore.projectorState(for: request.conversationID),
              let mappedPanelID = panelIDByConversationID[request.conversationID],
              let candidate = scanConversationCandidates(mintingIDs: false).first(where: {
                  $0.conversationID == request.conversationID && $0.panelID == mappedPanelID
              }) else {
            logReadAcknowledgement(
                request,
                result: .conversationNotFound,
                reason: "conversation_not_bound"
            )
            return .conversationNotFound
        }
        guard let workspace = store.state.workspacesByID[candidate.workspaceID],
              let tabID = workspace.tabID(containingPanelID: mappedPanelID)
                ?? workspace.rightAuxPanelTabLocation(containingPanelID: mappedPanelID)?.mainTabID else {
            logReadAcknowledgement(
                request,
                result: .conversationNotFound,
                reason: "panel_not_placed",
                before: candidate
            )
            return .conversationNotFound
        }
        let result = Self.readAcknowledgementResult(
            request: request,
            currentProjectionRunID: projectionStore.runID,
            currentProjectionGeneration: projector.generation,
            currentLatestSequence: projector.latestSequence,
            isUnread: workspace.tab(id: tabID)?.unreadPanelIDs.contains(mappedPanelID) == true
        )
        guard result == .acknowledged else {
            logReadAcknowledgement(
                request,
                result: result,
                reason: "boundary_evaluated",
                before: candidate,
                after: candidate
            )
            return result
        }

        _ = store.send(.markPanelNotificationsRead(
            workspaceID: candidate.workspaceID,
            panelID: mappedPanelID
        ))
        let updatedCandidate = scanConversationCandidates(mintingIDs: false).first(where: {
            $0.conversationID == request.conversationID && $0.panelID == mappedPanelID
        })
        logReadAcknowledgement(
            request,
            result: .acknowledged,
            reason: "unread_cleared",
            before: candidate,
            after: updatedCandidate
        )
        // The action may also drive SessionRuntimeStore's active ready -> idle
        // transition. Publish immediately; broadcastSessionList cancels the
        // coalesced store-action broadcast scheduled for the same mutation.
        broadcastSessionList()
        return .acknowledged
    }

    /// Shares the coordinator chat's read point with paired devices: the
    /// coordinator's workspace carries it, and a device's read moves it.
    /// Installing it advertises `coordinatorChatRead`. The app installs the
    /// coordinator controller's read point once, at launch.
    func installCoordinatorChatRead(_ readThrough: CoordinatorChatReadThrough) {
        coordinatorChatReadThrough = readThrough
        handler.coordinatorChatReadHandler = { [coordinatorChatReadBridge] request, device in
            coordinatorChatReadBridge.read(request, device: device)
        }
        // A read on this Mac or on a device moves it. Reads come with each
        // new message while a chat is on screen, so they are sent together.
        coordinatorChatReadObserver = readThrough.moves
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isEnabled else { return }
                self.scheduleSessionListBroadcast()
            }
    }

    /// Shares which of the coordinator's wake turns are quiet with paired
    /// devices, so their chats fold them as the Mac's does. The
    /// coordinator's workspace carries the revision of the quiet digests,
    /// and a device reads their keys when it changes. Installing it
    /// advertises `coordinatorQuietDigests`. The app installs the
    /// coordinator's controller once, at launch.
    func installCoordinatorQuietDigests(from controller: CoordinatorController) {
        coordinatorQuietDigestKeys = { [weak controller] in controller?.quietDigestKeys() ?? [] }
        handler.coordinatorQuietDigestsHandler = { [coordinatorQuietDigestsBridge] in
            coordinatorQuietDigestsBridge.digests()
        }
        // A mark comes once in a wake turn, so a new revision goes out at
        // once, while the turn may still be on a device's screen.
        coordinatorQuietDigestsObserver = controller.quietDigestChanges
            .sink { [weak self] in
                guard let self, self.isEnabled else { return }
                self.scheduleSessionListBroadcast()
            }
    }

    /// Shares the coordinator's own queue with paired devices: the messages
    /// for the coordinator that wait outside its conversation's send queue,
    /// so a device's chat lists them with the conversation's and can let
    /// them go or remove them. The coordinator's workspace carries the
    /// queue's revision, and a native device reads the queue when it
    /// changes. Installing it advertises `coordinatorQueue`. The app
    /// installs the coordinator's controller once, at launch.
    func installCoordinatorQueue(from controller: CoordinatorController) {
        coordinatorQueueController = controller
        handler.coordinatorQueueHandler = { [coordinatorQueueBridge] in
            coordinatorQueueBridge.queue()
        }
        // `@Published` sends before the change; the broadcast reads the
        // settled queue a turn later. It goes also while the Mac's chat is
        // closed.
        coordinatorQueueObserver = Publishers.Merge(
            Publishers.Merge3(
                controller.$queuedEntries.dropFirst().map { _ in () },
                controller.$pausedEntries.dropFirst().map { _ in () },
                controller.$heldSetToken.dropFirst().map { _ in () }
            ),
            controller.deviceNoticeChanges
        )
        .sink { [weak self] in
            guard let self else { return }
            // Still the queue before the change: a message that it sends,
            // or gives to the chat's field, leaves its files 7 days more.
            self.attachmentStore.renew(self.uploadsNamedByCoordinatorMessages())
            guard self.isEnabled else { return }
            self.scheduleSessionListBroadcast()
        }
        coordinatorTypedObserver = controller.typedEntries.sink { [weak self] entry in
            self?.noteCoordinatorTyped(entry)
        }
    }

    /// The coordinator's own conversation while its agent runs: the one in
    /// the coordinator's terminal, bound to a live session.
    private func coordinatorLiveConversationID() -> RemoteConversationID? {
        guard let panelID = store.state.coordinator?.panelID,
              let conversationID = conversationIDByPanelID[panelID],
              activeSessionIDByConversationID[conversationID] != nil else { return nil }
        return conversationID
    }

    /// Gives the coordinator the messages that paired devices queued for
    /// its conversation, at each change of them. This queue is in memory:
    /// the coordinator saves its copy, so that a quit of Toastty does not
    /// lose a device's message (`CoordinatorController.noteDeviceQueuedMessages`).
    /// By the conversation of the coordinator's panel now. After a Restart
    /// moved the coordinator to another panel, the messages that waited for
    /// the old conversation are not this one's: the list is then empty, and
    /// the coordinator's copy of them goes when the old queue is emptied.
    private func noteCoordinatorDeviceQueue() {
        guard let controller = coordinatorQueueController else { return }
        let conversationID = store.state.coordinator?.panelID.flatMap { conversationIDByPanelID[$0] }
        let entries = conversationID.map { sendQueue.entries(for: $0) } ?? []
        let messages = entries.compactMap(coordinatorDeviceMessage)
        guard messages != reportedCoordinatorDeviceMessages else { return }
        reportedCoordinatorDeviceMessages = messages
        controller.noteDeviceQueuedMessages(messages)
    }

    /// A device's queued message as the coordinator keeps it: the device's
    /// text and the uploads of its files with the names the user gave
    /// them. `nil` for a message from the Mac. Until the entry's uploads
    /// are recorded, the text names them, as Toastty would type it.
    private func coordinatorDeviceMessage(_ entry: RemoteSendQueue.Entry) -> CoordinatorController.DeviceQueuedMessage? {
        guard case .device = entry.origin else { return nil }
        guard let staged = stagedAttachmentsByQueuedRequest[.init(entry.request)] else {
            return .init(id: entry.clientRequestID, text: entry.deliveredText ?? entry.request.text)
        }
        return .init(
            id: entry.clientRequestID,
            text: entry.request.text,
            files: zip(staged.files, entry.request.attachments).map { file, attachment in
                .init(path: file.path, name: RemoteAttachmentPolicy.displayFilename(attachment.filename))
            }
        )
    }

    /// The coordinator's conversation can no longer take the messages that
    /// paired devices queued in it: its agent ended, or another agent took
    /// its terminal. The coordinator holds them, marked as not sent, so they
    /// are not lost (`CoordinatorController.holdMessagesOfEndedConversation`).
    /// A held message's uploads go once the coordinator saved its copies. Call
    /// before the entries leave the queue: the coordinator's saved copy of
    /// them goes then. Returns the IDs of the held messages.
    private func holdCoordinatorDeviceMessages(
        _ entries: [RemoteSendQueue.Entry],
        of conversationID: RemoteConversationID
    ) -> Set<String> {
        guard let controller = coordinatorQueueController,
              let panelID = panelIDByConversationID[conversationID],
              store.state.coordinator?.panelID == panelID else { return [] }
        let messages = entries.compactMap(coordinatorDeviceMessage)
        guard messages.isEmpty == false else { return [] }
        let held = controller.holdMessagesOfEndedConversation(messages)
        for entry in entries where held.ids.contains(entry.clientRequestID) {
            if held.keepsUploads.contains(entry.clientRequestID) {
                // The held message, or its saved copy, names them.
                releaseQueuedUploads(of: entry)
            } else {
                discardQueuedEntries([entry])
            }
        }
        return held.ids
    }

    /// The folders of the uploads that messages in the coordinator's own
    /// queue name, and its messages that a quit cut off.
    fileprivate func uploadsNamedByCoordinatorMessages() -> Set<String> {
        coordinatorQueueController?.foldersNamedByWaitingMessages(in: attachmentStoreDirectoryURL) ?? []
    }

    /// The coordinator's own queue now, for a device's read. The Stop's
    /// token goes with it only while that Stop holds messages, in either of
    /// the coordinator's queues.
    func coordinatorQueue() -> RemoteCoordinatorQueue {
        guard let controller = coordinatorQueueController else {
            return RemoteCoordinatorQueueProjection.queue(held: [], waiting: [], conversationID: nil, heldSetToken: nil)
        }
        let conversationID = coordinatorLiveConversationID()
        return RemoteCoordinatorQueueProjection.queue(
            held: controller.pausedEntries,
            waiting: controller.queuedEntries,
            conversationID: conversationID,
            heldSetToken: exposedHeldSetToken(controller, conversationID: conversationID),
            cutOffTurn: coordinatorCutOffTurn(controller, conversationID: conversationID),
            endedAgent: coordinatorEndedAgent(controller)
        )
    }

    /// The cut-off turn of the coordinator's live conversation, while the
    /// Mac's chat says so.
    private func coordinatorCutOffTurn(
        _ controller: CoordinatorController,
        conversationID: RemoteConversationID?
    ) -> RemoteCoordinatorCutOffTurn? {
        guard conversationID != nil else { return nil }
        return controller.cutOffMessage.map {
            RemoteCoordinatorQueueProjection.cutOffTurn($0, agent: controller.directSessionAgent)
        }
    }

    /// The coordinator's agent that ended by itself, or whose start failed,
    /// with the conversation that Resume goes on with: the one of the
    /// coordinator's terminal, which the resumed agent keeps. A direct
    /// session and an agent in that terminal are the same here.
    private func coordinatorEndedAgent(_ controller: CoordinatorController) -> RemoteCoordinatorEndedAgent? {
        guard let reason = controller.endedAgentReason else { return nil }
        var resumable: RemoteConversationID?
        if controller.canResumeEndedAgentFromDevice,
           let coordinator = store.state.coordinator, let panelID = coordinator.panelID,
           case .terminal(let terminal)? = store.state.workspacesByID[coordinator.workspaceID]?.panelState(for: panelID) {
            resumable = terminal.remoteConversationID
        }
        return RemoteCoordinatorEndedAgent(reason: reason, resumableConversationID: resumable)
    }

    /// The revision that the coordinator's workspace carries, or `nil` on a
    /// Mac without the coordinator.
    private func coordinatorQueueRevision() -> String? {
        guard let controller = coordinatorQueueController else { return nil }
        let conversationID = coordinatorLiveConversationID()
        return RemoteCoordinatorQueueProjection.revision(
            held: controller.pausedEntries,
            waiting: controller.queuedEntries,
            conversationID: conversationID,
            heldSetToken: exposedHeldSetToken(controller, conversationID: conversationID),
            cutOffTurn: coordinatorCutOffTurn(controller, conversationID: conversationID),
            endedAgent: coordinatorEndedAgent(controller)
        )
    }

    private func exposedHeldSetToken(
        _ controller: CoordinatorController,
        conversationID: RemoteConversationID?
    ) -> String? {
        let conversationQueueIsHeld = conversationID.map {
            sendQueue.isPaused(for: $0) && sendQueue.entries(for: $0).isEmpty == false
        } ?? false
        let isHeld = controller.pausedEntries.isEmpty == false || conversationQueueIsHeld
        return isHeld ? controller.heldSetToken : nil
    }

    /// A paired device's change to the coordinator's own queue. The gateway
    /// checked the device's send scope. The request names the coordinator's
    /// live conversation, and the Mac takes writes from devices for it.
    private func performCoordinatorQueueUpdate(
        _ request: RemoteConversationQueueUpdateRequest
    ) -> RemoteConversationQueueUpdateResult {
        let conversationID = request.conversationID
        guard let controller = coordinatorQueueController,
              coordinatorLiveConversationID() == conversationID else {
            return .conversationNotFound
        }
        guard sessionWritePolicy.isEnabled(for: conversationID) else { return .sessionWritesDisabled }
        switch request.action {
        case .coordinatorRemove:
            // As the Mac chat's Remove: the message will not be sent, so the
            // folders that it owns go too. When the queue cannot be saved
            // without it, it stays with its files, and the device is told.
            guard let id = request.clientRequestID else { return .unchanged }
            do {
                return try controller.removeQueuedEntry(id: id, discardingAttachments: true) != nil ? .updated : .unchanged
            } catch {
                return .failed
            }
        case .coordinatorResume:
            guard let token = exposedHeldSetToken(controller, conversationID: conversationID) else { return .unchanged }
            guard request.heldSetToken == token else { return .stale }
            // The conversation's queue goes first at an open prompt, as it
            // does at every prompt; the coordinator's set-aside entries
            // follow, in front of its later ones.
            if sendQueue.resume(conversationID) {
                broadcastSessionList()
                drainSendQueue(for: conversationID)
            }
            controller.resumeQueue()
            return .updated
        case .coordinatorSendCutOffAgain, .coordinatorDismissCutOff:
            // As the two buttons of the Mac chat's notice. The request
            // names the notice it saw: a later one is another message's.
            guard let cutOff = controller.cutOffMessage else { return .unchanged }
            guard request.clientRequestID == cutOff.messageID else { return .stale }
            if request.action == .coordinatorDismissCutOff {
                controller.dismissCutOffMessage()
                return .updated
            }
            do {
                try controller.sendCutOffMessageAgain()
                return .updated
            } catch {
                return .failed
            }
        case .remove, .resume, .coordinatorResumeAgent:
            return .unchanged
        }
    }

    /// A paired device's Resume after the coordinator's agent ended by
    /// itself. No live session has the conversation then, so the
    /// request names the conversation that Resume goes on with. The gateway
    /// checked the device's send scope. Resume starts an agent on the Mac,
    /// so the device also needs its start permission, as for a new session.
    private func resumeCoordinatorAgent(
        _ request: RemoteConversationQueueUpdateRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationQueueUpdateResult {
        guard let controller = coordinatorQueueController else { return .conversationNotFound }
        guard device.canStartSessions else { return .startNotAllowed }
        // An agent runs or starts already, or only a restart on the Mac helps.
        guard let resumable = coordinatorEndedAgent(controller)?.resumableConversationID else { return .unchanged }
        guard resumable == request.conversationID else { return .stale }
        guard sessionWritePolicy.isEnabled(for: resumable) else { return .sessionWritesDisabled }
        return controller.resumeEndedAgentFromDevice() ? .updated : .unchanged
    }

    /// Serves paired devices the images attached to the messages of the
    /// coordinator's chat, so their chats show them as the Mac's does, from
    /// `folders` only: where Toastty stores attached files. Installing it
    /// advertises `coordinatorAttachmentImages`. The app installs it once,
    /// at launch, with the coordinator.
    func installCoordinatorAttachmentImages(folders: [URL]) {
        handler.coordinatorAttachmentFolders = folders
        handler.coordinatorConversationEventsHandler = { [coordinatorConversationEventsBridge] conversationID in
            coordinatorConversationEventsBridge.events(conversationID)
        }
    }

    /// The events of the coordinator's conversation, by the coordinator's
    /// panel as the chat read does, or `nil` when `conversationID` is any
    /// other conversation.
    func coordinatorConversationEvents(_ conversationID: RemoteConversationID) -> [ConversationEvent]? {
        guard isReady, isEnabled,
              let coordinatorPanelID = store.state.coordinator?.panelID,
              panelIDByConversationID[conversationID] == coordinatorPanelID,
              let projector = projectionStore.projectorState(for: conversationID)
        else { return nil }
        return projector.events
    }

    /// The coordinator's quiet digests now, for a device's read.
    func coordinatorQuietDigests() -> RemoteCoordinatorQuietDigests {
        RemoteCoordinatorQuietDigests(keys: coordinatorQuietDigestKeys?() ?? [])
    }

    /// A paired device showed the coordinator's chat through the row of
    /// `request.eventID`. The gateway checked the device's read access. The
    /// read point moves to that row, by the event this Mac has for it, so
    /// the device's rounded times never decide which row was read. It only
    /// moves forward: a late or repeated read leaves it.
    func readCoordinatorChat(
        _ request: RemoteCoordinatorChatReadRequest,
        device: RemoteDeviceRecord
    ) -> RemoteCoordinatorChatReadResult {
        let result: RemoteCoordinatorChatReadResult
        if isReady, isEnabled, let readThrough = coordinatorChatReadThrough,
           let coordinatorPanelID = store.state.coordinator?.panelID,
           panelIDByConversationID[request.conversationID] == coordinatorPanelID {
            let projector = projectionStore.projectorState(for: request.conversationID)
            let events = projector?.events ?? []
            // A runtime event's identity counts up again in each run of the
            // reader: from an earlier run it can name another event now.
            let isFromThisRun = request.projectionRunID == projectionStore.runID
                && request.projectionGeneration == projector?.generation
            if RemoteCoordinatorChatReadPoint.durableEventID(request.eventID) != nil || isFromThisRun,
               let event = events.last(where: { $0.eventID == request.eventID }) {
                let candidate = RemoteCoordinatorChatReadPoint(eventID: event.eventID, timestamp: event.timestamp)
                let moved = readThrough.advance(to: candidate) { point in
                    point.eventID.flatMap { eventID in events.lastIndex { $0.eventID == eventID } }
                }
                result = moved ? .moved : .alreadyRead
            } else {
                result = .eventNotFound
            }
        } else {
            result = .noCoordinator
        }
        ToasttyLog.info(
            "Coordinator chat read evaluated",
            category: .automation,
            metadata: [
                "conversation_id": request.conversationID.rawValue.uuidString,
                "device_id": device.id.uuidString,
                "result": result.rawValue,
            ]
        )
        return result
    }

    /// Marks a subspace done or open again for a remote client, through the
    /// same reducer action as the sidebar checkbox, so its rules (subspaces
    /// only, an existing mark keeps its time) hold for every caller.
    func setWorkspaceDone(
        _ request: RemoteWorkspaceDoneRequest,
        device _: RemoteDeviceRecord
    ) -> RemoteWorkspaceDoneResult {
        var result = RemoteWorkspaceDoneResult.workspaceNotFound
        if isReady, let workspace = store.state.workspacesByID[request.workspaceID] {
            let task = sessionRuntimeStore.taskSpaceDoneMarkItem(workspaceID: request.workspaceID)
            let needsMerge = task?.record != nil && (task?.hasOpenPullRequest == true || task?.merge != nil)
            let completionUnavailable = task?.acceptsDoneMark == false && !needsMerge
            result = Self.workspaceDoneResult(
                requestedDone: request.done,
                isSubspace: store.state.subspaceParentIDsByWorkspaceID()[request.workspaceID] != nil,
                isDone: workspace.doneAt != nil,
                hasWorkInProgress: completionUnavailable || scanConversationCandidates(mintingIDs: false).contains { candidate in
                    guard candidate.workspaceID == request.workspaceID else { return false }
                    switch candidate.presentationStatus {
                    case .working?, .needsApproval?, .error?: return true
                    case .ready?, .idle?, nil: return false
                    }
                },
                acceptsDoneMark: !needsMerge,
                clientKnowsOpenPullRequestResult: request.knowsOpenPullRequestResult
            )
            if result == .updated {
                let didChange = store.send(.setWorkspaceDone(
                    workspaceID: request.workspaceID,
                    doneAt: request.done ? Date() : nil
                ))
                if didChange == false { result = .unchanged }
            }
        }
        ToasttyLog.info(
            "Remote workspace done request evaluated",
            category: .automation,
            metadata: [
                "workspace_id": request.workspaceID.uuidString,
                "done": String(request.done),
                "result": result.rawValue,
            ]
        )
        if result == .updated {
            // Publish now so the requesting client confirms its optimistic
            // check; this cancels the coalesced broadcast the store action
            // scheduled for the same change.
            broadcastSessionList()
        }
        return result
    }

    /// Sets or clears a session's "Flag for Later" mark for a remote client,
    /// through the same store call as the sidebar's context menu item. The
    /// Mac still clears the mark itself when the session starts new work.
    func setConversationFlag(
        _ request: RemoteConversationFlagRequest,
        device _: RemoteDeviceRecord
    ) -> RemoteConversationFlagResult {
        var result = RemoteConversationFlagResult.conversationNotFound
        // A fresh scan rather than the debounced conversation map, so a
        // session that ended a moment ago is refused instead of "updated".
        if isReady, let sessionID = scanConversationCandidates(mintingIDs: false)
            .first(where: { $0.conversationID == request.conversationID })?.activeSessionID {
            if sessionRuntimeStore.isLaterFlagged(sessionID: sessionID) == request.flagged {
                result = .unchanged
            } else {
                sessionRuntimeStore.setLaterFlag(sessionID: sessionID, isFlagged: request.flagged)
                result = .updated
            }
        }
        ToasttyLog.info(
            "Remote conversation flag request evaluated",
            category: .automation,
            metadata: [
                "conversation_id": request.conversationID.rawValue.uuidString,
                "flagged": String(request.flagged),
                "result": result.rawValue,
            ]
        )
        if result == .updated {
            broadcastSessionList()
        }
        return result
    }

    /// Closes a session's pane for a remote client, through the same controller
    /// as the sidebar's Close Session item. Like interrupt, it needs session
    /// writes, because it can stop a running agent.
    func closeConversation(
        _ request: RemoteConversationCloseRequest,
        device _: RemoteDeviceRecord
    ) -> RemoteConversationCloseResult {
        var result = RemoteConversationCloseResult.conversationNotFound
        // A fresh scan, as for flags, so a pane closed a moment ago is
        // reported missing rather than closed twice.
        if isReady, let candidate = scanConversationCandidates(mintingIDs: false)
            .first(where: { $0.conversationID == request.conversationID }) {
            if sessionWritePolicy.isEnabled(for: request.conversationID) == false {
                result = .sessionWritesDisabled
            } else if let sessionCloseController {
                result = switch sessionCloseController.closeSession(
                    panelID: candidate.panelID,
                    stopIfBusy: request.stopIfBusy,
                    confirmedWorkspaceCloseID: request.confirmedWorkspaceCloseID,
                    source: AppActionSource("remote_access", detail: "conversation_close")
                ) {
                case .closed: .closed
                case .confirmationRequired: .confirmationRequired
                case .workspaceCloseConfirmationRequired: .workspaceConfirmationRequired
                case .unsavedDocument: .unsavedDocument
                case .notFound: .conversationNotFound
                case .failed: .failed
                }
            } else {
                result = .failed
            }
        }
        ToasttyLog.info(
            "Remote conversation close request evaluated",
            category: .automation,
            metadata: [
                "conversation_id": request.conversationID.rawValue.uuidString,
                "stop_if_busy": String(request.stopIfBusy),
                "confirmed_workspace_close_id": request.confirmedWorkspaceCloseID?.uuidString ?? "none",
                "result": result.rawValue,
            ]
        )
        if result == .closed {
            syncConversations()
        }
        return result
    }

    /// A client offers the checkbox only on a quiet subspace, so a request
    /// to mark one done while a session works, waits on approval, or failed
    /// is late: an agent started after the tap. Refusing it keeps a delayed
    /// request from restoring a mark that new work just cleared. A task with
    /// an open pull request finishes through Merge, so the Mac refuses its
    /// mark even when a client offers the checkbox. A client that cannot
    /// decode that refusal, such as the v0.9.2 iPhone app, gets
    /// `workInProgress`, so it says the task can't be marked done instead
    /// of reporting a failed connection. Opening a task again is always
    /// allowed.
    nonisolated static func workspaceDoneResult(
        requestedDone: Bool,
        isSubspace: Bool,
        isDone: Bool,
        hasWorkInProgress: Bool,
        acceptsDoneMark: Bool,
        clientKnowsOpenPullRequestResult: Bool
    ) -> RemoteWorkspaceDoneResult {
        guard isSubspace else { return .notSubspace }
        guard isDone != requestedDone else { return .unchanged }
        if requestedDone, hasWorkInProgress { return .workInProgress }
        if requestedDone, acceptsDoneMark == false {
            return clientKnowsOpenPullRequestResult ? .hasOpenPullRequest : .workInProgress
        }
        return .updated
    }

    private func logReadAcknowledgement(
        _ request: RemoteConversationReadAcknowledgementRequest,
        result: RemoteConversationReadAcknowledgementResult,
        reason: String,
        before: ConversationCandidate? = nil,
        after: ConversationCandidate? = nil
    ) {
        ToasttyLog.info(
            "Remote conversation read acknowledgement evaluated",
            category: .automation,
            metadata: [
                "conversation_id": request.conversationID.rawValue.uuidString,
                "projection_run_id": request.projectionRunID.rawValue.uuidString,
                "projection_generation": String(request.projectionGeneration),
                "observed_through_sequence": String(request.observedThroughSequence),
                "result": result.rawValue,
                "reason": reason,
                "workspace_id": before?.workspaceID.uuidString ?? after?.workspaceID.uuidString ?? "unknown",
                "panel_id": before?.panelID.uuidString ?? after?.panelID.uuidString ?? "unknown",
                "provider": before?.provider.rawValue ?? after?.provider.rawValue ?? "unknown",
                "before_lifecycle": before?.registryState.rawValue ?? "unknown",
                "before_presentation": before?.presentationStatus?.rawValue ?? "none",
                "before_unread": before.map { String($0.isUnread) } ?? "unknown",
                "after_lifecycle": after?.registryState.rawValue ?? "unknown",
                "after_presentation": after?.presentationStatus?.rawValue ?? "none",
                "after_unread": after.map { String($0.isUnread) } ?? "unknown",
            ]
        )
    }

    nonisolated static func readAcknowledgementResult(
        request: RemoteConversationReadAcknowledgementRequest,
        currentProjectionRunID: RemoteProjectionRunID,
        currentProjectionGeneration: UInt64,
        currentLatestSequence: UInt64,
        isUnread: Bool
    ) -> RemoteConversationReadAcknowledgementResult {
        guard request.projectionRunID == currentProjectionRunID,
              request.projectionGeneration == currentProjectionGeneration else {
            return .staleBoundary
        }
        guard request.observedThroughSequence == currentLatestSequence else {
            return .staleBoundary
        }
        return isUnread ? .acknowledged : .alreadyRead
    }

    // MARK: - Conversation sync

    /// One row of the panel scan: a panel that currently represents (or last
    /// represented) a managed agent conversation.
    private struct ConversationCandidate {
        var conversationID: RemoteConversationID
        var provider: AgentKind
        var title: String
        var workspaceID: UUID
        var workspaceTitle: String
        var workspaceTabID: UUID
        var workspaceTabTitle: String
        var panelID: UUID

        var cwd: String?
        var activeSessionID: String?
        var runtimeBindingStartedAt: Date?
        var registryState: RemoteSessionState
        var presentationStatus: RemoteSessionPresentationStatus?
        var isUnread: Bool
        var statusDetail: String?
        var isFlaggedForLater: Bool
        var turnStartedAt: Date?
        var lastTurnDuration: TimeInterval?
        var waiting: SessionWaitingSummary?
        var updatedAt: Date
        var transcriptPath: String?
        var providerFeed: ManagedProviderConversationFeedSnapshot?
        var nativeBindingConfirmation: ManagedNativeSessionBindingConfirmation?

        var placement: RemoteConversationPlacement {
            RemoteConversationPlacement(
                workspaceID: workspaceID, workspaceTitle: workspaceTitle, panelID: panelID,
                workspaceTabID: workspaceTabID, workspaceTabTitle: workspaceTabTitle
            )
        }
    }

    private struct BootstrappedPromptAuthority {
        var managedSessionID: String
        var confirmation: ManagedNativeSessionBindingConfirmation
        var inputEpoch: RemoteInputEpoch
    }

    private func syncConversations(broadcast: Bool = true) {
        guard isTrackingConversations else { return }
        // Each changed binding below asks for a new session list. Build one
        // at the end: a relaunch binds every restored agent in one sync.
        let wasHoldingSessionList = holdsSessionListBroadcast
        holdsSessionListBroadcast = true
        let candidates = scanConversationCandidates(mintingIDs: true)
        var seenConversationIDs: Set<RemoteConversationID> = []
        var listChanged = false

        for candidate in candidates {
            guard ProviderTranscriptSupport.isManagedProvider(candidate.provider) else {
                continue
            }
            // A panel outside the tracked set is not seen, so the cleanup
            // below removes any state it had while the gateway was on.
            guard tracksPanel(candidate.panelID) else { continue }
            seenConversationIDs.insert(candidate.conversationID)

            if let projector = projectionStore.projectorState(for: candidate.conversationID),
               projector.provider != candidate.provider {
                removeConversationState(candidate.conversationID, holdsCoordinatorMessages: true)
                listChanged = true
            }

            let isNewRegistration = projectionStore.isConversationRegistered(candidate.conversationID) == false
            if isNewRegistration {
                projectionStore.registerConversation(
                    candidate.conversationID,
                    descriptor: RemoteConversationProjectionStore.ConversationDescriptor(
                        provider: candidate.provider,
                        title: candidate.title,
                        placement: candidate.placement,
                        cwd: candidate.cwd
                    ),
                    bindingID: UUID(),
                    runtimeBound: candidate.activeSessionID != nil,
                    at: candidate.runtimeBindingStartedAt ?? Date()
                )
                listChanged = true
            } else {
                projectionStore.updateDescriptor(
                    candidate.conversationID,
                    descriptor: RemoteConversationProjectionStore.ConversationDescriptor(
                        provider: candidate.provider,
                        title: candidate.title,
                        placement: candidate.placement,
                        cwd: candidate.cwd
                    )
                )
            }

            let previousActiveSessionID = activeSessionIDByConversationID[candidate.conversationID]
            if previousActiveSessionID != candidate.activeSessionID {
                bootstrappedPromptAuthorityByConversationID.removeValue(
                    forKey: candidate.conversationID
                )
                resumePromptStabilizationByConversationID.removeValue(forKey: candidate.conversationID)?.task.cancel()
            }
            if let activeSessionID = candidate.activeSessionID {
                if previousActiveSessionID != activeSessionID {
                    let reason: ConversationBindingChangeReason =
                        previousActiveSessionID == nil && isNewRegistration
                            ? .runtimeBound
                            : .runtimeResumed
                    let emitted = projectionStore.noteBinding(
                        for: candidate.conversationID,
                        reason: reason,
                        providerSessionFilePath: candidate.transcriptPath,
                        clearsProviderSessionFilePath: candidate.transcriptPath == nil,
                        bindingID: UUID(),
                        at: candidate.runtimeBindingStartedAt ?? Date()
                    )
                    broadcastEvents(emitted, for: candidate.conversationID)
                    activeSessionIDByConversationID[candidate.conversationID] = activeSessionID
                    listChanged = true
                } else if let rolloutPath = candidate.transcriptPath,
                          let projector = projectionStore.projectorState(for: candidate.conversationID),
                          projector.providerSessionFilePath != rolloutPath {
                    // The runtime was already known before its provider file.
                    // Attach the now-authoritative file binding without
                    // replacing the projector or its run/generation.
                    let reason: ConversationBindingChangeReason =
                        projector.providerSessionFilePath == nil ? .runtimeBound : .runtimeResumed
                    let emitted = projectionStore.noteBinding(
                        for: candidate.conversationID,
                        reason: reason,
                        providerSessionFilePath: rolloutPath,
                        bindingID: UUID(),
                        at: candidate.runtimeBindingStartedAt ?? Date()
                    )
                    broadcastEvents(emitted, for: candidate.conversationID)
                    listChanged = true
                }
            } else if previousActiveSessionID != nil {
                let emitted = projectionStore.noteBinding(
                    for: candidate.conversationID,
                    reason: .runtimeEnded,
                    clearsProviderSessionFilePath: candidate.transcriptPath == nil,
                    bindingID: UUID(),
                    at: Date()
                )
                broadcastEvents(emitted, for: candidate.conversationID)
                activeSessionIDByConversationID[candidate.conversationID] = nil
                listChanged = true
            }

            if let rolloutPath = candidate.transcriptPath {
                ensureTailer(for: candidate.conversationID, provider: candidate.provider, path: rolloutPath)
            } else if invalidateTranscriptBinding(
                for: candidate.conversationID,
                runtimeBound: candidate.activeSessionID != nil
            ) {
                listChanged = true
            }

            let directSession = self.directSession(forPanel: candidate.panelID)
            // A direct session reports its own turns and requests. The
            // hooks of its process report the same things a second time.
            if directSession == nil, syncProviderFeed(candidate) {
                listChanged = true
            }

            // SessionEnd retires Cursor's root identity while its terminal
            // process can remain alive (for example after /clear).
            if candidate.provider == .cursor,
               candidate.nativeBindingConfirmation == nil,
               let projector = projectionStore.projectorState(for: candidate.conversationID),
               case .openPrompt = projector.inputAvailability {
                let emitted = projectionStore.noteBinding(
                    for: candidate.conversationID,
                    reason: .runtimeResumed,
                    clearsProviderSessionFilePath: true,
                    bindingID: UUID(),
                    at: candidate.updatedAt
                )
                broadcastEvents(emitted, for: candidate.conversationID)
                listChanged = listChanged || !emitted.isEmpty
            }

            // Maintain the panel↔conversation maps used by send delivery and
            // the local-input hook.
            if panelIDByConversationID[candidate.conversationID] != candidate.panelID {
                if let previousPanelID = panelIDByConversationID[candidate.conversationID] {
                    if conversationIDByPanelID[previousPanelID] == candidate.conversationID {
                        conversationIDByPanelID[previousPanelID] = nil
                    }
                }
                if let previousConversationID = conversationIDByPanelID[candidate.panelID],
                   previousConversationID != candidate.conversationID,
                   panelIDByConversationID[previousConversationID] == candidate.panelID {
                    panelIDByConversationID[previousConversationID] = nil
                }
                panelIDByConversationID[candidate.conversationID] = candidate.panelID
                conversationIDByPanelID[candidate.panelID] = candidate.conversationID
            }

            if let authority = bootstrappedPromptAuthorityByConversationID[
                candidate.conversationID
            ],
               let unavailableReason = Self.bootstrapInvalidationReason(
                for: candidate.registryState
               ) {
                let emitted = projectionStore.invalidateConfirmedOpenPrompt(
                    for: candidate.conversationID,
                    expectedEpoch: authority.inputEpoch,
                    state: candidate.registryState,
                    reason: unavailableReason,
                    at: candidate.updatedAt
                )
                if emitted.isEmpty == false {
                    // Close the provisional prompt as soon as the native
                    // runtime reports a non-ready state; send-time checks
                    // remain a final race guard rather than the primary UI.
                    syncCoordinatorAvailability(for: candidate.conversationID)
                    broadcastEvents(emitted, for: candidate.conversationID)
                    listChanged = true
                }
            }

            // Keys that reached the terminal before the agent's start report
            // answered a question of that start, such as a login or a
            // folder-trust question, or they wait in the agent's prompt.
            // Toastty cannot tell which. So the first prompt then opens as
            // the user's draft: nothing is typed into it until the user
            // releases it, and the session does not stay "starting" until
            // a turn runs in the terminal.
            let opensAsLocalDraft = candidate.nativeBindingConfirmation
                .map(sessionRuntimeStore.nativeSessionBindingHasOnlyLocalInputAgainstIt) ?? false
            if candidate.provider != .cursor,
               directSession == nil,
               let activeSessionID = candidate.activeSessionID,
               let confirmation = candidate.nativeBindingConfirmation,
               candidate.registryState == .ready,
               confirmation.managedSessionID == activeSessionID,
               opensAsLocalDraft || sessionRuntimeStore.isNativeSessionBindingInputClean(confirmation),
               resumePromptHasSettled(for: candidate.conversationID, confirmation: confirmation) {
                let emitted = projectionStore.bootstrapConfirmedOpenPrompt(
                    for: candidate.conversationID,
                    at: confirmation.confirmedAt
                )
                if emitted.isEmpty == false,
                   let projector = projectionStore.projectorState(for: candidate.conversationID),
                   case .openPrompt(let epoch) = projector.inputAvailability {
                    bootstrappedPromptAuthorityByConversationID[candidate.conversationID] =
                        BootstrappedPromptAuthority(
                            managedSessionID: activeSessionID,
                            confirmation: confirmation,
                            inputEpoch: epoch
                        )
                    // Publish coordinator authority before clients receive the
                    // status event that exposes this prompt epoch.
                    syncCoordinatorAvailability(for: candidate.conversationID)
                    if opensAsLocalDraft {
                        // In the same step as the open prompt, so that no
                        // send can use it first.
                        let previous = coordinator.availability(for: candidate.conversationID)
                        coordinator.noteLocalInput(for: candidate.conversationID)
                        logCoordinatorAvailabilityTransition(
                            for: candidate.conversationID,
                            source: "local_input_before_start_report",
                            previous: previous
                        )
                    }
                    broadcastEvents(emitted, for: candidate.conversationID)
                    listChanged = true
                }
            }

            if let directSession, candidate.activeSessionID != nil {
                if syncDirectSessionState(directSession, for: candidate.conversationID) {
                    listChanged = true
                }
            } else {
                directSessionSyncByConversationID.removeValue(forKey: candidate.conversationID)
                projectionStore.setHostReadsTurnState(false, for: candidate.conversationID)
            }

            // Keep the coordinator's authoritative availability in step with
            // the projection so the session list and send gate agree.
            syncCoordinatorAvailability(for: candidate.conversationID)

            if let projector = projectionStore.projectorState(for: candidate.conversationID) {
                expireStaleQueueEntries(for: candidate.conversationID, bindingID: projector.bindingID)
            }
        }

        // Conversations whose panels disappeared or whose current runtime can
        // no longer provide a supported transcript must lose every live
        // binding. In particular, no old open-prompt epoch may survive behind
        // a registry-derived read-only row.
        let trackedConversationIDs = Set(tailersByConversationID.keys)
            .union(activeSessionIDByConversationID.keys)
            .union(panelIDByConversationID.keys)
            .union(pendingSendCorrelator.conversationIDs)
            .union(sendQueue.conversationIDs)
            .union(projectionStore.registeredConversationIDs)
        for conversationID in trackedConversationIDs where seenConversationIDs.contains(conversationID) == false {
            // Its agent ended, or its panel closed or is no longer followed.
            // Only the coordinator's own panel holds messages, and only
            // while it is followed: a narrowed gateway dropped the devices'
            // messages first.
            removeConversationState(conversationID, holdsCoordinatorMessages: true)
            listChanged = true
        }

        // Deliver queued messages only now, after bindings, panel maps, and
        // availability are settled for every conversation.
        drainSendQueues()

        // The write controls are for remote clients, so they list sessions
        // only while the gateway is on.
        let controllableSessions = isEnabled
            ? buildConversationSummaries().filter { ProviderTranscriptSupport.isManagedProvider($0.provider) }
            : []
        if writeControllableSessions != controllableSessions {
            writeControllableSessions = controllableSessions
        }

        holdsSessionListBroadcast = wasHoldingSessionList
        if heldSessionListBroadcast || (broadcast && (listChanged || candidates.isEmpty == false)) {
            broadcastSessionList()
        }
    }

    /// Pushes the projector's authoritative availability into the coordinator.
    /// The coordinator preserves a local draft against a stale republish, so
    /// this is safe to call on every sync.
    private func syncCoordinatorAvailability(for conversationID: RemoteConversationID) {
        guard let projector = projectionStore.projectorState(for: conversationID) else { return }
        defer {
            // The coordinator only tracks a turn once it knows the
            // conversation, which `setProviderAvailability` below guarantees.
            coordinator.setTurnEpoch(projector.turnEpoch, for: conversationID)
        }
        if let authority = bootstrappedPromptAuthorityByConversationID[conversationID] {
            guard case .openPrompt(let epoch) = projector.inputAvailability,
                  epoch == authority.inputEpoch else {
                bootstrappedPromptAuthorityByConversationID.removeValue(forKey: conversationID)
                let previous = coordinator.availability(for: conversationID)
                coordinator.setProviderAvailability(projector.inputAvailability, for: conversationID)
                logCoordinatorAvailabilityTransition(
                    for: conversationID,
                    source: "provider_projection",
                    previous: previous
                )
                return
            }
        }
        let previous = coordinator.availability(for: conversationID)
        coordinator.setProviderAvailability(projector.inputAvailability, for: conversationID)
        logCoordinatorAvailabilityTransition(
            for: conversationID,
            source: "provider_projection",
            previous: previous
        )
    }

    /// SessionStart identifies the resumed launch while its terminal composer
    /// can still be starting. Wait before authorizing its first send. Keep
    /// the wait tied to the launch even if its feed rebuilds the projection.
    private func resumePromptHasSettled(
        for conversationID: RemoteConversationID,
        confirmation: ManagedNativeSessionBindingConfirmation
    ) -> Bool {
        guard sessionRuntimeStore.awaitsResumePromptStabilization(sessionID: confirmation.managedSessionID) else {
            return true
        }
        if resumePromptStabilizationByConversationID[conversationID]?.confirmation == confirmation {
            return false
        }
        resumePromptStabilizationByConversationID.removeValue(forKey: conversationID)?.task.cancel()
        let delay = claudePromptStabilizationDelay
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, Task.isCancelled == false,
                  self.resumePromptStabilizationByConversationID[conversationID]?.confirmation == confirmation else {
                return
            }
            self.resumePromptStabilizationByConversationID.removeValue(forKey: conversationID)
            guard self.sessionRuntimeStore.completeResumePromptStabilization(confirmation) else { return }
            // Read the current runtime, prompt state and local input again.
            self.syncConversations()
        }
        resumePromptStabilizationByConversationID[conversationID] = (confirmation, task)
        return false
    }

    /// Claude's completion hook precedes the terminal composer's final reset.
    /// Delay only the prompt-open authority; transcript content and ready state
    /// remain current while the compose bar stays fail-closed.
    private func refreshPromptStabilization(for conversationID: RemoteConversationID) {
        let token = projectionStore.projectorState(for: conversationID)?
            .pendingPromptStabilizationToken
        if let existing = promptStabilizationWorkByConversationID[conversationID],
           existing.token == token {
            return
        }

        promptStabilizationWorkByConversationID
            .removeValue(forKey: conversationID)?
            .task.cancel()
        guard let token else { return }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: self.claudePromptStabilizationDelay)
            } catch {
                return
            }
            guard Task.isCancelled == false,
                  self.isTrackingConversations,
                  self.promptStabilizationWorkByConversationID[conversationID]?.token == token else {
                return
            }
            self.promptStabilizationWorkByConversationID.removeValue(forKey: conversationID)
            let emitted = self.projectionStore.completePromptStabilization(
                for: conversationID,
                token: token,
                at: Date()
            )
            guard emitted.isEmpty == false else { return }
            self.syncCoordinatorAvailability(for: conversationID)
            self.broadcastEvents(emitted, for: conversationID)
            self.drainSendQueue(for: conversationID)
            ToasttyLog.debug(
                "Remote prompt stabilization completed",
                category: .automation,
                metadata: [
                    "conversation_id": conversationID.rawValue.uuidString,
                ]
            )
        }
        promptStabilizationWorkByConversationID[conversationID] = PromptStabilizationWork(
            token: token,
            task: task
        )
    }

    private func logCoordinatorAvailabilityTransition(
        for conversationID: RemoteConversationID,
        source: String,
        previous: RemoteInputAvailability
    ) {
        let current = coordinator.availability(for: conversationID)
        guard current != previous else { return }
        ToasttyLog.info(
            "Remote input availability changed",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "source": source,
                "previous": Self.availabilityLogLabel(previous),
                "current": Self.availabilityLogLabel(current),
            ]
        )
    }

    private static func availabilityLogLabel(_ availability: RemoteInputAvailability) -> String {
        switch availability {
        case .unavailable(let reason):
            "unavailable:\(reason.rawValue)"
        case .openPrompt(let epoch):
            "open_prompt:\(epoch.bindingID.uuidString):\(epoch.counter)"
        case .pendingInteraction(let interactionIDs):
            "pending_interaction:\(interactionIDs.count)"
        case .localDraft(let epoch):
            "local_draft:\(epoch.bindingID.uuidString):\(epoch.counter)"
        }
    }

    private static func conversationPlacements(
        in state: AppState, activePanels: Set<UUID>
    ) -> [UUID: RemoteConversationPlacement] {
        var placements: [UUID: RemoteConversationPlacement] = [:]
        for workspace in state.workspacesByID.values {
            for (panelID, panel) in workspace.allPanelsByID {
                guard case .terminal(let terminal) = panel,
                      activePanels.contains(panelID) || terminal.remoteConversationID != nil
                        || terminal.resumeRecord != nil,
                      let tabID = workspace.tabID(containingPanelID: panelID)
                        ?? workspace.rightAuxPanelTabLocation(containingPanelID: panelID)?.mainTabID,
                      let tab = workspace.tab(id: tabID) else { continue }
                placements[panelID] = RemoteConversationPlacement(
                    workspaceID: workspace.id, workspaceTitle: workspace.title, panelID: panelID,
                    workspaceTabID: tab.id, workspaceTabTitle: tab.displayTitle
                )
            }
        }
        return placements
    }

    private func scanConversationCandidates(mintingIDs: Bool) -> [ConversationCandidate] {
        let registry = sessionRuntimeStore.sessionRegistry
        var candidates: [ConversationCandidate] = []
        var seenPanelIDs: Set<UUID> = []

        for workspace in store.state.workspacesByID.values {
            for (panelID, panelState) in workspace.allPanelsByID {
                guard case .terminal(let terminalState) = panelState else { continue }

                let activeSessionID = registry.activeSessionIDByPanelID[panelID]
                let activeRecord = activeSessionID.flatMap { registry.sessionsByID[$0] }
                // Use the same projected panel status as Toastty's desktop UI.
                // Looking at the raw active record here would miss projection
                // such as child activity, stopped ready/error sessions, and
                // focus-driven idle transitions.
                let panelStatus = sessionRuntimeStore.panelStatus(for: panelID)
                guard let tabID = workspace.tabID(containingPanelID: panelID)
                    ?? workspace.rightAuxPanelTabLocation(containingPanelID: panelID)?.mainTabID,
                      let workspaceTab = workspace.tab(id: tabID) else {
                    continue
                }
                let isUnread = workspaceTab.unreadPanelIDs.contains(panelID)
                let hasLiveAgent = activeRecord.map { $0.isActive && $0.agent != .processWatch } ?? false
                let restorableProvider = terminalState.resumeRecord?.agent
                let restorableFeed = terminalState.resumeRecord.flatMap { resumeRecord in
                    sessionRuntimeStore.providerConversationFeed(
                        provider: resumeRecord.agent,
                        nativeSessionID: resumeRecord.nativeSessionID
                    )
                }
                let hasRestorableTranscript = terminalState.remoteConversationID != nil
                    && (
                        restorableProvider.map(ProviderTranscriptSupport.hasFileTranscript) == true
                            || restorableFeed != nil
                    )
                guard hasLiveAgent || hasRestorableTranscript else { continue }
                guard seenPanelIDs.insert(panelID).inserted else { continue }

                let conversationID: RemoteConversationID
                if let existing = terminalState.remoteConversationID {
                    conversationID = existing
                } else if mintingIDs {
                    // Only a tracked panel gets an identity.
                    guard tracksPanel(panelID) else { continue }
                    let minted = RemoteConversationID()
                    guard store.send(.updateTerminalPanelRemoteConversationID(
                        panelID: panelID,
                        remoteConversationID: minted
                    )) else {
                        continue
                    }
                    conversationID = minted
                } else {
                    continue
                }

                let provider: AgentKind
                if hasLiveAgent, let activeRecord {
                    provider = activeRecord.agent
                } else if let restorableProvider {
                    provider = restorableProvider
                } else {
                    continue
                }
                // Both Codex rollout files and Claude transcript files are
                // recorded as the resume record's sessionFilePath.
                let transcriptPath = ProviderTranscriptSupport.hasFileTranscript(provider)
                    && terminalState.resumeRecord?.agent == provider
                    ? terminalState.resumeRecord?.sessionFilePath
                    : nil
                let providerFeed = activeSessionID.flatMap {
                    sessionRuntimeStore.providerConversationFeed(managedSessionID: $0)
                } ?? restorableFeed
                let nativeBindingConfirmation: ManagedNativeSessionBindingConfirmation? =
                    activeRecord.flatMap { record in
                        guard ProviderTranscriptSupport.isManagedProvider(record.agent),
                              let confirmation = sessionRuntimeStore.nativeSessionBindingConfirmation(
                                  for: record.sessionID
                              ),
                              confirmation.agent == record.agent,
                              confirmation.panelID == panelID else { return nil }
                        // Cursor's hooks confirm a launch-scoped identity. It
                        // has no file transcript or persisted resume contract.
                        if record.agent == .cursor {
                            return providerFeed?.nativeSessionID == confirmation.nativeSessionID
                                ? confirmation : nil
                        }
                        guard let resumeRecord = terminalState.resumeRecord,
                              confirmation.nativeSessionID == resumeRecord.nativeSessionID,
                              confirmation.sessionFilePath == resumeRecord.sessionFilePath else {
                            return nil
                        }
                        return confirmation
                    }

                candidates.append(ConversationCandidate(
                    conversationID: conversationID,
                    provider: provider,
                    // Same precedence as the sidebar row, so a provider's
                    // generated name reaches remote clients too.
                    title: activeRecord?.displayTitleOverride
                        ?? activeRecord?.providerSessionName
                        ?? terminalState.displayPanelLabel,
                    workspaceID: workspace.id,
                    workspaceTitle: workspace.title,
                    workspaceTabID: workspaceTab.id,
                    workspaceTabTitle: workspaceTab.displayTitle,
                    panelID: panelID,
                    cwd: activeRecord?.cwd ?? terminalState.resumeRecord?.cwd,
                    activeSessionID: hasLiveAgent ? activeSessionID : nil,
                    runtimeBindingStartedAt: hasLiveAgent ? activeRecord?.startedAt : nil,
                    registryState: activeRecord.flatMap { record in
                        record.status.map { Self.remoteState(for: $0.kind) }
                    } ?? (hasLiveAgent ? .starting : .offline),
                    presentationStatus: panelStatus.map {
                        Self.remotePresentationStatus(
                            for: $0.status.kind,
                            isUnread: isUnread
                        )
                    },
                    isUnread: isUnread,
                    statusDetail: Self.remoteStatusDetail(from: panelStatus?.status.detail),
                    isFlaggedForLater: hasLiveAgent
                        && activeSessionID.map(sessionRuntimeStore.isLaterFlagged(sessionID:)) == true,
                    turnStartedAt: panelStatus?.turnStartedAt,
                    lastTurnDuration: panelStatus?.lastTurnDuration,
                    waiting: panelStatus?.projection.isWaitingOnChildren == true
                        ? panelStatus?.waitingSummary
                        : nil,
                    updatedAt: max(
                        activeRecord?.updatedAt ?? terminalState.resumeRecord?.capturedAt ?? .distantPast,
                        providerFeed?.updatedAt ?? .distantPast
                    ),
                    transcriptPath: transcriptPath,
                    providerFeed: providerFeed,
                    nativeBindingConfirmation: nativeBindingConfirmation
                ))
            }
        }

        return candidates.sorted { lhs, rhs in
            (lhs.workspaceTitle, lhs.title, lhs.conversationID.rawValue.uuidString)
                < (rhs.workspaceTitle, rhs.title, rhs.conversationID.rawValue.uuidString)
        }
    }

    /// With `holdsCoordinatorMessages`, a device's message that waited for
    /// the coordinator's conversation is held by the coordinator: the
    /// conversation ends because of its agent or its panel. The end of all
    /// tracking passes false and drops such messages, as before.
    private func removeConversationState(_ conversationID: RemoteConversationID, holdsCoordinatorMessages: Bool = false) {
        if holdsCoordinatorMessages {
            _ = holdCoordinatorDeviceMessages(sendQueue.entries(for: conversationID), of: conversationID)
        }
        promptStabilizationWorkByConversationID.removeValue(forKey: conversationID)?.task.cancel()
        resumePromptStabilizationByConversationID.removeValue(forKey: conversationID)?.task.cancel()
        cancelPendingSendConfirmations(for: conversationID)
        if projectionStore.isConversationRegistered(conversationID) {
            publishResnapshotRequired(for: conversationID)
        }
        tailersByConversationID.removeValue(forKey: conversationID)?.stop(reason: "conversation_removed")
        conversationIDsAwaitingReplayResnapshot.remove(conversationID)
        projectionStore.removeConversation(conversationID)
        coordinator.removeConversation(conversationID)
        controlCPromptEpochByConversationID.removeValue(forKey: conversationID)
        activeSessionIDByConversationID.removeValue(forKey: conversationID)
        bootstrappedPromptAuthorityByConversationID.removeValue(forKey: conversationID)
        providerFeedIdentityByConversationID.removeValue(forKey: conversationID)
        providerFeedLastFingerprintByConversationID.removeValue(forKey: conversationID)
        directSessionSyncByConversationID.removeValue(forKey: conversationID)
        // No report of the session reaches this conversation from here
        // on, so its text must not be given to a device later.
        liveTextBroadcaster.forget(conversationID)
        pendingSendCorrelator.discard(for: conversationID)
        discardQueuedEntries(sendQueue.removeAll(for: conversationID))
        sendQueue.removeConversation(conversationID)
        if let panelID = panelIDByConversationID.removeValue(forKey: conversationID),
           conversationIDByPanelID[panelID] == conversationID {
            conversationIDByPanelID.removeValue(forKey: panelID)
        }

    }

    /// Who reads a summary. The per-session write policy limits remote
    /// devices only, so a summary for the Mac leaves it out.
    private enum SummaryAudience {
        case remoteDevices
        case mac
    }

    private func buildConversationSummaries() -> [RemoteConversationSummary] {
        scanConversationCandidates(mintingIDs: false).map { conversationSummary(for: $0, audience: .remoteDevices) }
    }

    private func conversationSummary(
        for candidate: ConversationCandidate,
        audience: SummaryAudience
    ) -> RemoteConversationSummary {
        // Codex conversations with a live projection report
        // transcript-derived state; everything else stays
        // presentation-derived and read-only.
        if let projector = projectionStore.projectorState(for: candidate.conversationID) {
            // Availability comes from the coordinator, which merges the
            // projector's provider transitions with local-draft
            // invalidation and honors the per-session write opt-in — the
            // client's compose bar must never open when writes are off.
            let providerAvailability = coordinator.availability(for: candidate.conversationID)
            let availability = audience == .mac
                ? providerAvailability
                : sessionWritePolicy.inputAvailability(
                    providerAvailability: providerAvailability,
                    for: candidate.conversationID
                )
            return RemoteConversationSummary(
                conversationID: candidate.conversationID,
                provider: candidate.provider,
                title: candidate.title,
                placement: candidate.placement,
                cwd: candidate.cwd,
                executionProfile: projector.executionProfile,
                state: projector.state,
                presentationStatus: candidate.presentationStatus,
                statusDetail: candidate.statusDetail,
                inputAvailability: availability,
                pendingInteractionPreview: RemotePendingInteractionPreviewFormatter.make(
                    from: projectionStore.pendingInteractions(for: candidate.conversationID)
                ),
                isFlaggedForLater: candidate.isFlaggedForLater,
                turnStartedAt: candidate.turnStartedAt,
                lastTurnDuration: candidate.lastTurnDuration,
                waiting: candidate.waiting,
                inputControl: inputControl(for: candidate, audience: audience),
                projectionGeneration: projector.generation,
                latestSequence: projector.latestSequence,
                updatedAt: max(projector.updatedAt, candidate.updatedAt)
            )
        }
        return RemoteConversationSummary(
            conversationID: candidate.conversationID,
            provider: candidate.provider,
            title: candidate.title,
            placement: candidate.placement,
            cwd: candidate.cwd,
            state: candidate.registryState,
            presentationStatus: candidate.presentationStatus,
            statusDetail: candidate.statusDetail,
            inputAvailability: .unavailable(reason: .unknownProviderState),
            isFlaggedForLater: candidate.isFlaggedForLater,
            turnStartedAt: candidate.turnStartedAt,
            lastTurnDuration: candidate.lastTurnDuration,
            waiting: candidate.waiting,
            latestSequence: 0,
            updatedAt: candidate.updatedAt
        )
    }

    private static func remoteState(for kind: SessionStatusKind) -> RemoteSessionState {
        switch kind {
        case .idle, .ready:
            return .ready
        case .working:
            return .working
        case .needsApproval:
            return .awaitingInput
        case .error:
            return .error
        }
    }

    private static func bootstrapInvalidationReason(
        for state: RemoteSessionState
    ) -> RemoteInputUnavailableReason? {
        switch state {
        case .ready:
            nil
        case .starting:
            .starting
        case .working:
            .working
        case .awaitingInput:
            .unknownProviderState
        case .interrupted:
            .interrupted
        case .ended:
            .ended
        case .error:
            .error
        case .offline:
            .offline
        }
    }

    nonisolated static func remotePresentationStatus(
        for kind: SessionStatusKind,
        isUnread: Bool
    ) -> RemoteSessionPresentationStatus {
        switch kind {
        case .idle:
            return .idle
        case .working:
            return .working
        case .needsApproval:
            return .needsApproval
        case .ready:
            return isUnread ? .ready : .idle
        case .error:
            return .error
        }
    }

    /// Reads the exact desktop detail source and passes it through the shared
    /// wire normalization used by every summary producer.
    nonisolated static func remoteStatusDetail(from detail: String?) -> String? {
        let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return RemoteConversationSummary.normalizedStatusDetail(trimmed)
    }

    // MARK: - Transcript tailers

    /// Replays a bounded launch-scoped provider snapshot into the same
    /// projector used by native transcript files. A new snapshot ID denotes
    /// an unreconcilable branch/rewrite and therefore starts a new generation.
    @discardableResult
    private func syncProviderFeed(_ candidate: ConversationCandidate) -> Bool {
        guard let feed = candidate.providerFeed,
              feed.provider == candidate.provider else {
            providerFeedIdentityByConversationID.removeValue(forKey: candidate.conversationID)
            providerFeedLastFingerprintByConversationID.removeValue(forKey: candidate.conversationID)
            return false
        }
        let identity = ProviderFeedIdentity(
            provider: feed.provider,
            nativeSessionID: feed.nativeSessionID,
            snapshotID: feed.snapshotID
        )
        let previousIdentity = providerFeedIdentityByConversationID[candidate.conversationID]
        let previousFingerprint = providerFeedLastFingerprintByConversationID[candidate.conversationID]
        let previousObservationIndex = previousFingerprint.flatMap { fingerprint in
            feed.observations.lastIndex { $0.fingerprint == fingerprint }
        }
        let feedWasRewritten = previousIdentity == identity
            && previousFingerprint != nil
            && previousObservationIndex == nil
        var changed = false
        if let previousIdentity, previousIdentity != identity || feedWasRewritten {
            discardPendingSendCorrelation(for: candidate.conversationID)
            projectionStore.forceResnapshot(
                for: candidate.conversationID,
                bindingID: UUID(),
                at: feed.updatedAt
            )
            publishResnapshotRequired(for: candidate.conversationID)
            if let tailer = tailersByConversationID.removeValue(forKey: candidate.conversationID) {
                let path = tailer.fileURL.path
                let provider = tailer.provider
                tailer.stop(reason: "provider_feed_rewritten")
                startTailer(for: candidate.conversationID, provider: provider, path: path)
            }
            changed = true
        }
        providerFeedIdentityByConversationID[candidate.conversationID] = identity

        let bindingIsAuthoritative = candidate.activeSessionID != nil
            && candidate.nativeBindingConfirmation?.nativeSessionID == feed.nativeSessionID
            && candidate.nativeBindingConfirmation?.agent == feed.provider
        let observationsToIngest: ArraySlice<ProviderTranscriptObservation>
        if previousIdentity == identity,
           feedWasRewritten == false,
           let previousObservationIndex {
            observationsToIngest = feed.observations.suffix(from: previousObservationIndex + 1)
        } else {
            observationsToIngest = feed.observations[...]
        }
        let observations = observationsToIngest.map { observation in
            guard observation.mayAuthorizeCurrentRuntime && bindingIsAuthoritative == false else {
                return observation
            }
            var historical = observation
            historical.mayAuthorizeCurrentRuntime = false
            return historical
        }
        let stamped = stampPendingSends(observations, for: candidate.conversationID)
        let emitted = projectionStore.ingest(stamped, for: candidate.conversationID)
        // Provider feeds are bounded snapshots and only their new suffix is
        // parsed here, so extracting links on the main actor stays cheap.
        projectionStore.noteLinkedFileReferences(
            RemoteConversationProjectionStore.linkedFileReferences(in: observations),
            for: candidate.conversationID)
        refreshPromptStabilization(for: candidate.conversationID)
        syncCoordinatorAvailability(for: candidate.conversationID)
        broadcastEvents(emitted, for: candidate.conversationID)
        if let lastFingerprint = feed.observations.last?.fingerprint {
            providerFeedLastFingerprintByConversationID[candidate.conversationID] = lastFingerprint
        } else {
            providerFeedLastFingerprintByConversationID.removeValue(forKey: candidate.conversationID)
        }
        return changed || emitted.isEmpty == false
    }

    private func ensureTailer(for conversationID: RemoteConversationID, provider: AgentKind, path: String) {
        if let existing = tailersByConversationID[conversationID] {
            if existing.fileURL.path == path {
                return
            }
            existing.stop(reason: "transcript_path_changed")
            tailersByConversationID[conversationID] = nil
        }
        startTailer(for: conversationID, provider: provider, path: path)
    }

    /// A nil path is authoritative: stop watching the previous file and, for
    /// a live runtime, mint a fresh binding epoch so stale transcript state
    /// cannot continue authorizing remote input while metadata is absent.
    @discardableResult
    private func invalidateTranscriptBinding(
        for conversationID: RemoteConversationID,
        runtimeBound: Bool
    ) -> Bool {
        tailersByConversationID.removeValue(forKey: conversationID)?.stop(reason: "transcript_path_cleared")

        guard let projector = projectionStore.projectorState(for: conversationID),
              projector.providerSessionFilePath != nil else {
            return false
        }
        // A hook feed normally has no file. Only losing an actual file
        // binding invalidates pending sends; a routine feed sync does not.
        discardPendingSendCorrelation(for: conversationID)
        if runtimeBound {
            let emitted = projectionStore.noteBinding(
                for: conversationID,
                reason: .runtimeResumed,
                clearsProviderSessionFilePath: true,
                bindingID: UUID(),
                at: Date()
            )
            broadcastEvents(emitted, for: conversationID)
        } else {
            projectionStore.clearProviderSessionFilePath(for: conversationID)
        }
        return true
    }

    private func coordinatorPageCache(
        for conversationID: RemoteConversationID, path: String, provider: AgentKind
    ) -> CoordinatorTranscriptPageCache? {
        guard let coordinator = store.state.coordinator, let panel = coordinator.panelID,
              case .terminal(let terminal)? = store.state.workspacesByID[coordinator.workspaceID]?.panelState(for: panel),
              terminal.remoteConversationID == conversationID, let record = terminal.resumeRecord,
              record.sessionFilePath == path, record.agent == provider else { return nil }
        return CoordinatorTranscriptPageCache(url: coordinatorPageCacheURL, nativeSessionID: record.nativeSessionID)
    }

    private func startTailer(for conversationID: RemoteConversationID, provider: AgentKind, path: String) {
        guard ProviderTranscriptSupport.hasFileTranscript(provider) else { return }
        // Every fresh tailer replays from byte zero. Discard correlation before
        // constructing it so historical same-text input cannot confirm a send
        // accepted against the previous file/tailer lifetime.
        discardPendingSendCorrelation(for: conversationID)
        let generation = conversationTrackingGeneration
        let pageCache = coordinatorPageCache(for: conversationID, path: path, provider: provider)
        let tailer = RemoteTranscriptTailer(
            conversationID: conversationID,
            fileURL: URL(filePath: path),
            provider: provider,
            makeParser: {
                guard let parser = ProviderTranscriptSupport.makeParser(for: provider) else {
                    preconditionFailure("file transcript provider is missing a parser")
                }
                return parser
            },
            pageCache: pageCache,
            currentPage: { [weak self] in
                guard let self,
                      case .page(let page) = self.projectionStore.conversationEvents(
                          for: conversationID, before: nil, limit: CoordinatorChatModel.pageSize
                      ) else { return nil }
                return CoordinatorTranscriptPage(
                    events: page, cardMessages: self.projectionStore.cardMessages(for: conversationID)
                )
            }
        ) { [weak self] conversationID, event in
            self?.handleTailerEvent(conversationID, event, generation: generation)
        }
        tailersByConversationID[conversationID] = tailer
        tailer.start()
    }

    private func handleTailerEvent(
        _ conversationID: RemoteConversationID,
        _ event: RemoteTranscriptTailer.Event,
        generation: UInt64
    ) {
        // A detached tailer can deliver one final callback after cancellation.
        // Once tracking has ended — or a later activation has begun — it
        // must not rebuild projection state from the previous transcript.
        guard isTrackingConversations, generation == conversationTrackingGeneration else { return }
        switch event {
        case .observations(let observations, let linkedFileReferences):
            if let panelID = panelIDByConversationID[conversationID], directSession(forPanel: panelID) != nil {
                ingestDirectSessionHistory(observations, linkedFileReferences: linkedFileReferences, for: conversationID)
                return
            }
            // Stamp the confirming user message for any pending remote send
            // before it enters the projection, so the sending device can tell
            // its own send apart from another device's identical text.
            let stamped = stampPendingSends(
                observations, for: conversationID,
                usesClaudeFileTimestamps: tailersByConversationID[conversationID]?.provider == .claude
            )
            let previousProfile = projectionStore.projectorState(for: conversationID)?.executionProfile
            let emitted = projectionStore.ingest(stamped, for: conversationID)
            projectionStore.noteLinkedFileReferences(linkedFileReferences, for: conversationID)
            refreshPromptStabilization(for: conversationID)
            // A newly ingested transcript can open the prompt; keep the
            // coordinator in step before broadcasting.
            syncCoordinatorAvailability(for: conversationID)
            // Profile reports have no transcript sequence or lifecycle event.
            // Publish them through the session list even when nothing else
            // changed, so an in-session model switch reaches subscribers.
            let profileChanged = previousProfile != projectionStore.projectorState(for: conversationID)?.executionProfile
            publishTailerEvents(emitted, for: conversationID, sessionListChanged: profileChanged)
            drainSendQueue(for: conversationID)

        case .verifiedPageAvailable, .initialReadStarted, .initialReadUnavailable:
            notifyLocalSubscribers(of: conversationID)
            coordinatorCardMessagesChanged(in: conversationID)

        case .initialReadComplete:
            if conversationIDsAwaitingReplayResnapshot.remove(conversationID) != nil {
                publishResnapshotRequired(for: conversationID)
                broadcastSessionList()
            } else {
                notifyLocalSubscribers(of: conversationID)
                // The whole conversation is known only now, so the card
                // list the phone gets can change even when the read
                // published no events.
                coordinatorCardMessagesChanged(in: conversationID)
            }

        case .fileReplaced:
            // Unreconcilable rewrite: discard this conversation's sequence
            // space and re-read the file from the start under a fresh
            // generation. Discard delivery correlation before any early exit;
            // `startTailer` defensively repeats this for every replay path.
            discardPendingSendCorrelation(for: conversationID)
            guard let tailer = tailersByConversationID[conversationID] else { return }
            let path = tailer.fileURL.path
            let provider = tailer.provider
            tailer.stop(reason: "file_replaced")
            tailersByConversationID[conversationID] = nil
            projectionStore.forceResnapshot(for: conversationID, bindingID: UUID(), at: Date())
            publishResnapshotRequired(for: conversationID)
            startTailer(for: conversationID, provider: provider, path: path)
            broadcastSessionList()
        }
    }

    // MARK: - Direct sessions

    /// Makes `session` the way in and out of the conversation in its panel.
    /// From now on Toastty types nothing into that panel's terminal for the
    /// conversation, and the terminal's own input does not count as a draft.
    func attachDirectSession(_ session: any DirectConversationSession) {
        directSessionsByPanelID[session.panelID] = session
        syncConversations()
    }

    /// Ends what `attachDirectSession` began, for this session only: a
    /// later session of the same panel stays attached.
    func detachDirectSession(_ session: any DirectConversationSession) {
        guard directSessionsByPanelID[session.panelID] === session else { return }
        directSessionsByPanelID.removeValue(forKey: session.panelID)
        if let conversationID = conversationIDByPanelID[session.panelID] {
            directSessionSyncByConversationID.removeValue(forKey: conversationID)
            liveTextBroadcaster.forget(conversationID)
            // The conversation can go on in the panel's terminal, as after
            // Continue in Terminal. A terminal agent's turn end is a report
            // again, and its prompt needs the time to settle.
            projectionStore.setHostReadsTurnState(false, for: conversationID)
        }
        syncConversations()
    }

    /// Whether the panel's conversation takes each turn's start and end
    /// from a direct session's process; see
    /// `ConversationProjector.hostReadsTurnState`.
    func hostReadsTurnState(inPanel panelID: UUID) -> Bool {
        conversationIDByPanelID[panelID].flatMap { projectionStore.projectorState(for: $0) }?.hostReadsTurnState == true
    }

    /// Takes the text that a direct session's agent writes now, for the
    /// paired devices. The text goes into no event and no saved state.
    func noteDirectSessionPartialText(
        _ text: DirectSessionPartialText?,
        from session: any DirectConversationSession
    ) {
        guard directSessionsByPanelID[session.panelID] === session,
              let conversationID = conversationIDByPanelID[session.panelID] else { return }
        // Only the session that the conversation follows has rows to come.
        liveTextBroadcaster.note(
            directSession(forPanel: session.panelID) === session ? text : nil,
            for: conversationID
        )
    }

    /// The panel's direct session, while the managed session that it runs
    /// for is the panel's active one. Another agent that starts in the
    /// panel's terminal replaces that managed session, and then nothing of
    /// the new agent's conversation goes to the old agent's process.
    private func directSession(forPanel panelID: UUID) -> (any DirectConversationSession)? {
        guard let session = directSessionsByPanelID[panelID],
              sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.sessionID == session.sessionID else {
            return nil
        }
        return session
    }

    /// The panel's agent is a direct session, and its process is not
    /// attached now: between the end of the process and the start of the
    /// agent that follows it, as during Continue in Terminal. A message for
    /// it must not go to the panel's terminal, which is a plain shell.
    private func lacksItsDirectSession(panelID: UUID) -> Bool {
        guard directSession(forPanel: panelID) == nil,
              let active = sessionRuntimeStore.sessionRegistry.activeSession(for: panelID) else { return false }
        return sessionRuntimeStore.isDirectSession(sessionID: active.sessionID)
    }

    /// Takes what a direct session observed. The observations go into the
    /// projection as the transcript file's do. A user message that carries
    /// the ID of a send is that send's receipt.
    func ingestDirectSessionObservations(
        _ observations: [ProviderTranscriptObservation],
        from session: any DirectConversationSession
    ) {
        guard isTrackingConversations,
              directSession(forPanel: session.panelID) === session,
              let conversationID = conversationIDByPanelID[session.panelID],
              activeSessionIDByConversationID[conversationID] != nil,
              let projector = projectionStore.projectorState(for: conversationID) else {
            // No projection follows the session yet. The next sync asks it
            // for its state.
            return
        }
        if directSessionSyncByConversationID[conversationID]?.bindingID != projector.bindingID {
            directSessionSyncByConversationID[conversationID] = (projector.bindingID, Date())
            projectionStore.setHostReadsTurnState(true, for: conversationID)
        }
        // Codex starts a turn some time before it writes the turn's user
        // message. A send's deadline waits for a turn that runs, as it does
        // for a Codex session in a terminal.
        let tracksCodexTurns = projector.provider == .codex
        let stamped = observations.map { observation -> ProviderTranscriptObservation in
            defer {
                if tracksCodexTurns { trackCodexTurn(observation, for: conversationID) }
            }
            guard case .transcript(.userMessage(let payload)) = observation.payload,
                  let clientRequestID = payload.clientRequestID else { return observation }
            let stamped = pendingSendCorrelator.stampReceipt(observation, for: conversationID)
            _ = confirmPendingSend(conversationID: conversationID, clientRequestID: clientRequestID)
            return stamped
        }
        let previousProfile = projector.executionProfile
        let emitted = projectionStore.ingest(stamped, for: conversationID)
        projectionStore.noteLinkedFileReferences(
            RemoteConversationProjectionStore.linkedFileReferences(in: stamped),
            for: conversationID
        )
        syncCoordinatorAvailability(for: conversationID)
        broadcastEvents(
            emitted,
            for: conversationID,
            sessionListChanged: previousProfile != projectionStore.projectorState(for: conversationID)?.executionProfile
        )
        drainSendQueue(for: conversationID)
    }

    /// Gives the projector of the conversation's current runtime binding
    /// the session's turn state and waiting requests, once for each
    /// binding. Returns whether the projection changed.
    private func syncDirectSessionState(
        _ session: any DirectConversationSession,
        for conversationID: RemoteConversationID
    ) -> Bool {
        guard let projector = projectionStore.projectorState(for: conversationID),
              directSessionSyncByConversationID[conversationID]?.bindingID != projector.bindingID else {
            return false
        }
        projectionStore.setHostReadsTurnState(true, for: conversationID)
        let observations = session.currentStateObservations()
        guard observations.isEmpty == false else {
            // The agent's process is not up yet. Its first report comes
            // through `ingestDirectSessionObservations`.
            return false
        }
        directSessionSyncByConversationID[conversationID] = (projector.bindingID, Date())
        let emitted = projectionStore.ingest(observations, for: conversationID)
        syncCoordinatorAvailability(for: conversationID)
        broadcastEvents(emitted, for: conversationID)
        return emitted.isEmpty == false
    }

    /// The transcript file of a direct session gives the conversation's
    /// history: what an earlier process of the conversation wrote, from
    /// before this app run or before the projection was built again. It has
    /// no say over the prompt, and a record from after the session began to
    /// report is left to the session, which gives it with its receipt.
    private func ingestDirectSessionHistory(
        _ observations: [ProviderTranscriptObservation],
        linkedFileReferences: [String],
        for conversationID: RemoteConversationID
    ) {
        let reportsSince = directSessionSyncByConversationID[conversationID]?.at
        let history = observations.compactMap { observation -> ProviderTranscriptObservation? in
            if let reportsSince, observation.timestamp > reportsSince { return nil }
            var observation = observation
            observation.mayAuthorizeCurrentRuntime = false
            return observation
        }
        let emitted = projectionStore.ingest(history, for: conversationID)
        // A file reference counts only with a record that the projection
        // took. The reader's list covers the whole batch.
        projectionStore.noteLinkedFileReferences(
            history.count == observations.count
                ? linkedFileReferences
                : RemoteConversationProjectionStore.linkedFileReferences(in: history),
            for: conversationID
        )
        publishTailerEvents(emitted, for: conversationID)
    }

    private func publishTailerEvents(
        _ events: [ConversationEvent],
        for conversationID: RemoteConversationID,
        sessionListChanged: Bool = false
    ) {
        // A long replay can overflow the live buffer of a phone that opens
        // the conversation mid-replay. Send one resnapshot when the file
        // catches up, whether it is the whole transcript or direct-session history.
        if tailersByConversationID[conversationID]?.isReadingInitialContent == true {
            if events.isEmpty == false || sessionListChanged {
                conversationIDsAwaitingReplayResnapshot.insert(conversationID)
            }
        } else {
            broadcastEvents(events, for: conversationID, sessionListChanged: sessionListChanged)
        }
    }

    /// Types `text` plus Return into the panel's terminal, or gives it to
    /// the panel's direct session.
    private func deliverInput(
        _ text: String,
        clientRequestID: String,
        deliveryMode: RemoteMessageDeliveryMode,
        panelID: UUID
    ) -> TerminalInputDeliveryResult {
        if let session = directSession(forPanel: panelID) {
            return session.send(text: text, clientRequestID: clientRequestID, deliveryMode: deliveryMode)
        }
        guard lacksItsDirectSession(panelID: panelID) == false else { return .unavailable }
        return terminalRuntimeRegistry.sendRemoteText(
            text,
            submit: true,
            panelID: panelID,
            focusPolicy: .preserveFirstResponder
        )
    }

    // MARK: - Broadcasting

    private func broadcastEvents(
        _ events: [ConversationEvent],
        for conversationID: RemoteConversationID,
        sessionListChanged: Bool = false
    ) {
        guard isTrackingConversations, let projector = projectionStore.projectorState(for: conversationID) else {
            return
        }
        if !events.isEmpty {
            if isEnabled {
                server.broadcast(.conversationEvents(ConversationEventPage(
                    conversationID: conversationID,
                    projectionRunID: projectionStore.runID,
                    projectionGeneration: projector.generation,
                    events: events,
                    latestSequence: projector.latestSequence,
                    firstAvailableSequence: projector.firstAvailableSequence,
                    historyTruncated: projector.firstAvailableSequence > 1
                )))
            }
            notifyLocalSubscribers(of: conversationID)
            if events.contains(where: RemoteConversationProjectionStore.isCardEvent) {
                coordinatorCardMessagesChanged(in: conversationID)
            }
        }
        // Status-bearing events change the list rows too.
        if sessionListChanged || events.contains(where: { $0.kind == .statusChanged || $0.kind == .sessionBindingChanged }) {
            broadcastSessionList()
        }
    }

    /// Publishes changed conversation rows: the session list to gateway
    /// clients, and a change notice to each in-app subscriber whose summary
    /// differs from the one it last saw.
    private func broadcastSessionList() {
        guard isTrackingConversations else { return }
        heldSessionListBroadcast = holdsSessionListBroadcast
        guard holdsSessionListBroadcast == false else { return }
        sessionListBroadcastTask?.cancel()
        sessionListBroadcastTask = nil
        if isEnabled {
            let snapshot = makeSessionList(at: Date())
            lastBroadcastTaskBoard = snapshot.tasks
            publishedDoneMarkRefusals = Set(snapshot.workspaces.filter { $0.acceptsDoneMark == false }.map(\.id))
            logRemotePresentationChanges(in: snapshot)
            server.broadcast(.sessionList(snapshot))
        }
        notifyLocalSubscribersOfSummaryChanges()
    }

    /// Tells gateway clients and in-app subscribers that the conversation's
    /// event sequence restarted.
    private func publishResnapshotRequired(for conversationID: RemoteConversationID) {
        if isEnabled {
            server.broadcast(.resnapshotRequired(conversationID: conversationID))
        }
        notifyLocalSubscribers(of: conversationID)
    }

    private func notifyLocalSubscribers(of conversationID: RemoteConversationID) {
        guard localSubscriptions.isEmpty == false,
              let panelID = panelIDByConversationID[conversationID] else { return }
        for subscription in localSubscriptions.values where subscription.panelID == panelID {
            subscription.changes.yield()
        }
    }

    private func notifyLocalSubscribersOfSummaryChanges() {
        guard localSubscriptions.isEmpty == false else { return }
        let candidates = scanConversationCandidates(mintingIDs: false)
        for (id, subscription) in localSubscriptions {
            let summary = localSummary(forPanel: subscription.panelID, in: candidates)
            guard summary != subscription.publishedSummary else { continue }
            localSubscriptions[id]?.publishedSummary = summary
            subscription.changes.yield()
        }
    }

    /// The summary an in-app reader gets for a tracked panel.
    private func localSummary(
        forPanel panelID: UUID,
        in candidates: [ConversationCandidate]
    ) -> RemoteConversationSummary? {
        guard let conversationID = conversationIDByPanelID[panelID],
              let candidate = candidates.first(where: {
                  $0.panelID == panelID && $0.conversationID == conversationID
              }) else { return nil }
        return conversationSummary(for: candidate, audience: .mac)
    }

    private func logRemotePresentationChanges(in snapshot: RemoteSessionListSnapshot) {
        let current = Dictionary(uniqueKeysWithValues: snapshot.conversations.map { summary in
            let state = RemotePresentationDiagnosticState(
                provider: summary.provider,
                workspaceID: summary.placement.workspaceID,
                panelID: summary.placement.panelID,
                lifecycleState: summary.state,
                presentationStatus: summary.presentationStatus,
                isUnread: Self.panelIsUnread(
                    workspaceID: summary.placement.workspaceID,
                    panelID: summary.placement.panelID,
                    state: store.state
                )
            )
            return (summary.conversationID, state)
        })

        let conversationIDs = Set(loggedPresentationStateByConversationID.keys).union(current.keys)
        for conversationID in conversationIDs.sorted(by: {
            $0.rawValue.uuidString < $1.rawValue.uuidString
        }) {
            let previous = loggedPresentationStateByConversationID[conversationID]
            let next = current[conversationID]
            guard previous != next else { continue }

            let reference = next ?? previous
            ToasttyLog.info(
                "Remote session presentation changed",
                category: .automation,
                metadata: [
                    "conversation_id": conversationID.rawValue.uuidString,
                    "change": previous == nil ? "added" : (next == nil ? "removed" : "updated"),
                    "workspace_id": reference?.workspaceID?.uuidString ?? "unknown",
                    "panel_id": reference?.panelID?.uuidString ?? "unknown",
                    "provider": reference?.provider.rawValue ?? "unknown",
                    "previous_lifecycle": previous?.lifecycleState.rawValue ?? "none",
                    "previous_presentation": previous?.presentationStatus?.rawValue ?? "none",
                    "previous_unread": previous.map { String($0.isUnread) } ?? "none",
                    "current_lifecycle": next?.lifecycleState.rawValue ?? "none",
                    "current_presentation": next?.presentationStatus?.rawValue ?? "none",
                    "current_unread": next.map { String($0.isUnread) } ?? "none",
                ]
            )
        }
        loggedPresentationStateByConversationID = current
    }

    nonisolated private static func panelIsUnread(
        workspaceID: UUID?,
        panelID: UUID?,
        state: AppState
    ) -> Bool {
        guard let workspaceID,
              let panelID,
              let workspace = state.workspacesByID[workspaceID],
              let tabID = workspace.tabID(containingPanelID: panelID)
                ?? workspace.rightAuxPanelTabLocation(containingPanelID: panelID)?.mainTabID else {
            return false
        }
        return workspace.tab(id: tabID)?.unreadPanelIDs.contains(panelID) == true
    }

    func performQuestionAnswer(_ request: RemoteQuestionAnswerRequest, device: RemoteDeviceRecord) -> RemoteQuestionAnswerResult {
        guard device.scopes.contains(.send) else { return .rejected(reason: .sendScopeDenied) }
        guard sessionWritePolicy.isEnabled(for: request.conversationID) else { return .rejected(reason: .sessionWritesDisabled) }
        guard isReady else { return .rejected(reason: .notBound) }
        return submitQuestionAnswer(request, origin: .device(device))
    }

    private enum QuestionAnswerOrigin {
        case device(RemoteDeviceRecord)
        case local
    }

    private func submitQuestionAnswer(
        _ request: RemoteQuestionAnswerRequest,
        origin: QuestionAnswerOrigin
    ) -> RemoteQuestionAnswerResult {
        guard let panelID = panelIDByConversationID[request.conversationID],
              let sessionID = activeSessionIDByConversationID[request.conversationID] else {
            return .rejected(reason: .notBound)
        }
        guard let interaction = projectionStore.pendingInteractions(for: request.conversationID)
            .first(where: { $0.id == request.interactionID }) else { return .rejected(reason: .notPending) }
        guard interaction.inputEpoch == request.expectedInputEpoch else { return .rejected(reason: .epochMismatch) }
        guard interaction.responseID == request.responseID else { return .rejected(reason: .notPending) }
        switch origin {
        case .device(let device):
            if interaction.kind == .permission, device.canApprovePermissions == false {
                return .rejected(reason: .approvalsDisabled)
            }
        case .local:
            // A terminal's permission prompt is answered in the terminal. A
            // direct session has no such prompt: its request takes the
            // answer from here.
            guard interaction.kind == .question || directSession(forPanel: panelID) != nil else {
                return .rejected(reason: .unsupported)
            }
        }
        if let session = directSession(forPanel: panelID) {
            let answeredBy: RemoteInteractionAnswerer = switch origin {
            case .device(let device): .device(id: device.id, name: device.name)
            case .local: .mac
            }
            return session.answer(responseID: request.responseID, answers: request.answers, answeredBy: answeredBy)
        }
        return sessionRuntimeStore.submitClaudeQuestion(request, sessionID: sessionID, panelID: panelID)
    }

    // MARK: - Gated free-form send

    private func performRemoteAttachmentSend(_ request: RemoteMessageSendRequest, device: RemoteDeviceRecord) async -> RemoteMessageSendResult {
        if coordinator.hasProcessed(request.clientRequestID, for: request.conversationID) { return .duplicate }
        let staged: RemoteMessageAttachmentStore.Staged
        do { staged = try await attachmentStore.stage(request.attachments, forQueuedMessage: request.deliveryMode == .queue) }
        catch RemoteMessageAttachmentStore.StorageError.invalidAttachments { return .rejected(reason: .invalidAttachments) }
        catch { return .rejected(reason: .attachmentStorageUnavailable) }
        let result: RemoteMessageSendResult
        // Staging suspends. Re-read authorization and every input gate only
        // after it completes; delivery itself remains synchronous.
        if !Task.isCancelled, let currentDevice = deviceStore.devices.first(where: {
            $0.id == device.id && !$0.isRevoked && $0.authKind == .native && $0.scopes.contains(.send)
        }) {
            result = performRemoteSend(request, device: currentDevice, deliveredText: staged.deliveryText(for: request), staged: staged)
        } else { result = .rejected(reason: .sendScopeDenied) }
        switch result {
        case .accepted, .uncertain, .queued: break
        case .rejected, .duplicate: await attachmentStore.discard(staged)
        }
        return result
    }

    /// Who asked for a send. Only the in-app entry point creates `.mac`; a
    /// gateway request always carries the paired device that sent it.
    private enum InputOrigin {
        case device(RemoteDeviceRecord)
        /// An in-app caller on this Mac. `byUser` is true when a person sent
        /// the message.
        case mac(byUser: Bool)

        /// Whether a person acted now, which moves the panel's last user
        /// input time.
        var isUserAction: Bool {
            switch self {
            case .device: true
            case .mac(let byUser): byUser
            }
        }

        var queueOrigin: RemoteSendQueue.Entry.Origin {
            switch self {
            case .device(let device): .device(device.id)
            case .mac: .mac
            }
        }

        var logLabel: String {
            switch self {
            case .device: "device"
            case .mac: "mac"
            }
        }
    }

    /// Whether input from `origin` may reach `panelID` at all. A device needs
    /// a ready listener. The Mac needs a subscription that holds the panel.
    private func acceptsInput(from origin: InputOrigin, panelID: UUID) -> Bool {
        switch origin {
        case .device:
            isReady
        case .mac:
            localSubscriptions.values.contains { $0.panelID == panelID }
        }
    }

    private func deliveryContext(
        for conversationID: RemoteConversationID,
        panelID: UUID,
        device: RemoteDeviceRecord
    ) -> RemoteInputCoordinator.DeliveryContext {
        deliveryContext(for: conversationID, panelID: panelID, origin: .device(device))
    }

    private func deliveryContext(
        for conversationID: RemoteConversationID,
        panelID: UUID,
        origin: InputOrigin
    ) -> RemoteInputCoordinator.DeliveryContext {
        let isSurfaceReadyForInput: Bool
        if let session = directSession(forPanel: panelID) {
            isSurfaceReadyForInput = session.acceptsInput
        } else if lacksItsDirectSession(panelID: panelID) {
            isSurfaceReadyForInput = false
        } else {
            let promptState = terminalRuntimeRegistry.promptState(panelID: panelID)
            isSurfaceReadyForInput = promptState != .unavailable && promptState != .exited
        }
        // Send scope and the per-session write policy limit remote devices.
        // The Mac has neither.
        let deviceHasSendScope: Bool
        let sessionWritesEnabled: Bool
        switch origin {
        case .device(let device):
            deviceHasSendScope = device.scopes.contains(.send)
            sessionWritesEnabled = sessionWritePolicy.isEnabled(for: conversationID)
        case .mac:
            deviceHasSendScope = true
            sessionWritesEnabled = true
        }
        // A managed agent TUI commonly reports `.busy` even when its own
        // provider lifecycle says the composer is open. Provider availability
        // remains authoritative; this check only rejects a missing or exited
        // surface.
        return RemoteInputCoordinator.DeliveryContext(
            deviceHasSendScope: deviceHasSendScope,
            sessionWritesEnabled: sessionWritesEnabled,
            isBoundToLiveSurface: followsThePanelsSession(conversationID, panelID: panelID),
            isSurfaceReadyForInput: isSurfaceReadyForInput
        )
    }

    /// Whether the conversation's projection follows the managed session
    /// that is the panel's active one. An agent that starts in the panel
    /// replaces that session at once, and the projection follows when the
    /// registry's change has settled. In between, the prompt state is the
    /// old session's and says nothing about the new agent: after Continue
    /// in Terminal it is the direct session's open prompt, while Claude
    /// Code is not up in the terminal yet.
    private func followsThePanelsSession(_ conversationID: RemoteConversationID, panelID: UUID) -> Bool {
        guard let sessionID = activeSessionIDByConversationID[conversationID] else { return false }
        return sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.sessionID == sessionID
    }

    // MARK: - Queue, steer, and stop

    /// Holds a message on the Mac for the next open prompt. Accepted whenever
    /// the conversation could accept a live send later; the open-prompt gate
    /// runs at delivery time, not here.
    private func enqueueRemoteSend(
        _ request: RemoteMessageSendRequest,
        origin: InputOrigin,
        staged: RemoteMessageAttachmentStore.Staged?
    ) -> RemoteMessageSendResult {
        let conversationID = request.conversationID
        guard let panelID = panelIDByConversationID[conversationID],
              acceptsInput(from: origin, panelID: panelID),
              let projector = projectionStore.projectorState(for: conversationID) else {
            return .rejected(reason: .notBound)
        }
        if coordinator.hasProcessed(request.clientRequestID, for: conversationID) {
            return .duplicate
        }
        let context = deliveryContext(for: conversationID, panelID: panelID, origin: origin)
        if let rejection = RemoteInputCoordinator.commonRejection(for: request, context: context) {
            return .rejected(reason: rejection)
        }
        // The phone queued against the runtime it saw. A different binding
        // means a resumed or relaunched agent; the client must re-read state.
        guard request.expectedInputEpoch.bindingID == projector.bindingID else {
            return .rejected(reason: .turnMismatch)
        }
        let entry = RemoteSendQueue.Entry(
            request: request,
            origin: origin.queueOrigin,
            bindingID: projector.bindingID,
            deliveredText: staged?.deliveryText(for: request),
            enqueuedAt: Date()
        )
        let result: RemoteMessageSendResult
        switch sendQueue.enqueue(entry) {
        case .queued(let position):
            if origin.isUserAction {
                lastRemoteUserInputAtByPanelID[panelID] = entry.enqueuedAt
            }
            if let staged {
                stagedAttachmentsByQueuedRequest[.init(request)] = staged
                // The coordinator's copy names the uploads with the user's
                // names from now on.
                noteCoordinatorDeviceQueue()
            }
            result = .queued(position: position)
        case .duplicate:
            result = .duplicate
        case .full:
            result = .rejected(reason: .queueFull)
        }
        ToasttyLog.info(
            "Remote send queued",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "client_request_id": request.clientRequestID,
                "origin": origin.logLabel,
                "result": String(describing: result),
                "queue_depth": String(sendQueue.entries(for: conversationID).count),
            ]
        )
        if case .queued = result {
            broadcastSessionList()
            // The prompt may already be open (the turn ended while the phone
            // still showed it working); deliver without waiting for a sync.
            drainSendQueue(for: conversationID)
        }
        return result
    }

    /// Types a message into the running turn. Same terminal path as a prompt
    /// send; the turn gate replaces the open-prompt gate.
    private func performRemoteSteer(
        _ request: RemoteMessageSendRequest,
        origin: InputOrigin,
        deliveredText: String?
    ) -> RemoteMessageSendResult {
        let conversationID = request.conversationID
        guard let panelID = panelIDByConversationID[conversationID],
              acceptsInput(from: origin, panelID: panelID),
              let projector = projectionStore.projectorState(for: conversationID) else {
            return .rejected(reason: .notBound)
        }
        guard Self.steerCapableProviders.contains(projector.provider) else {
            return .rejected(reason: .steerUnavailable)
        }
        let context = deliveryContext(for: conversationID, panelID: panelID, origin: origin)
        switch coordinator.evaluateSteer(request, context: context) {
        case .duplicate:
            return .duplicate
        case .reject(let reason):
            return .rejected(reason: reason)
        case .accept(let turnEpoch):
            recordRemoteInput(panelID: panelID, byUserNow: origin.isUserAction)
            let typedText = AgentPasteText.keepingImagePathsAsText(deliveredText ?? request.text)
            let deliveryStartedAt = Date()
            let delivery = deliverInput(
                typedText,
                clientRequestID: request.clientRequestID,
                deliveryMode: .steer,
                panelID: panelID
            )
            if delivery != .unavailable {
                recordPromptDelivery(panelID: panelID, at: deliveryStartedAt)
            }
            switch delivery {
            case .unavailable:
                return .rejected(reason: .surfaceUnavailable)
            case .uncertain:
                coordinator.markSteerUncertain(request)
                recordUnconfirmedDelivery(panelID: panelID)
                recordPendingSend(
                    request, for: conversationID, deliveredText: typedText, startedAt: deliveryStartedAt,
                    confirmationTimeout: steerConfirmationTimeout, deliveryMode: .steer
                )
                broadcastSessionList()
                return .uncertain
            case .delivered:
                coordinator.markSteerDelivered(request)
                recordPendingSend(
                    request, for: conversationID, deliveredText: typedText, startedAt: deliveryStartedAt,
                    confirmationTimeout: steerConfirmationTimeout, deliveryMode: .steer
                )
                ToasttyLog.info(
                    "Remote steer delivered",
                    category: .automation,
                    metadata: [
                        "conversation_id": conversationID.rawValue.uuidString,
                        "client_request_id": request.clientRequestID,
                        "origin": origin.logLabel,
                    ]
                )
                broadcastSessionList()
                return .accepted(epoch: turnEpoch)
            }
        }
    }

    func performQueueUpdate(
        _ request: RemoteConversationQueueUpdateRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationQueueUpdateResult {
        let conversationID = request.conversationID
        // No live session has the conversation that a Resume of the
        // coordinator's ended agent names.
        guard isReady, panelIDByConversationID[conversationID] != nil || request.action == .coordinatorResumeAgent else {
            return .conversationNotFound
        }
        let result: RemoteConversationQueueUpdateResult
        switch request.action {
        case .coordinatorResumeAgent:
            result = resumeCoordinatorAgent(request, device: device)
        case .coordinatorRemove, .coordinatorResume, .coordinatorSendCutOffAgain, .coordinatorDismissCutOff:
            result = performCoordinatorQueueUpdate(request)
        case .remove:
            if let clientRequestID = request.clientRequestID,
               let removed = sendQueue.remove(clientRequestID: clientRequestID, for: conversationID) {
                discardQueuedEntries([removed])
                // Every device that queued or saw it learns it will not be
                // typed; the removing device also drops its own record.
                noteQueuedSendDropped(removed, for: conversationID)
                result = .updated
            } else {
                result = .unchanged
            }
        case .resume:
            result = sendQueue.resume(conversationID) ? .updated : .unchanged
        }
        ToasttyLog.info(
            "Remote queue update evaluated",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "action": request.action.rawValue,
                "result": result.rawValue,
            ]
        )
        if result == .updated {
            broadcastSessionList()
            if request.action == .resume { drainSendQueue(for: conversationID) }
        } else if result == .stale {
            // The device acted on a queue it no longer has: the revision it
            // reads next tells it so.
            broadcastSessionList()
        }
        return result
    }

    /// Sends the provider's interrupt key for the turn the client names and
    /// holds the queue, so nothing starts a new turn right after the stop.
    func performRemoteInterrupt(
        _ request: RemoteConversationInterruptRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationInterruptResult {
        performInterrupt(request, origin: .device(device))
    }

    /// The one interrupt path for a paired device and for the Mac. As for a
    /// send, the origin decides which caller checks apply.
    private func performInterrupt(
        _ request: RemoteConversationInterruptRequest,
        origin: InputOrigin
    ) -> RemoteConversationInterruptResult {
        let conversationID = request.conversationID
        guard let panelID = panelIDByConversationID[conversationID],
              acceptsInput(from: origin, panelID: panelID) else {
            return .rejected(reason: .notBound)
        }
        let context = deliveryContext(for: conversationID, panelID: panelID, origin: origin)
        let result: RemoteConversationInterruptResult
        switch coordinator.evaluateInterrupt(
            for: conversationID,
            expectedTurnEpoch: request.expectedTurnEpoch,
            context: context
        ) {
        case .reject(let reason):
            result = .rejected(reason: reason)
        case .accept:
            recordRemoteInput(panelID: panelID, byUserNow: origin.isUserAction)
            let directSession = self.directSession(forPanel: panelID)
            let delivery = directSession?.interrupt() ?? terminalRuntimeRegistry.sendRemoteInterrupt(
                panelID: panelID,
                focusPolicy: .preserveFirstResponder
            )
            if delivery == .delivered {
                sendQueue.pause(conversationID)
                // An in-app sender holds its own waiting messages too, so a
                // Stop from any app holds the same messages.
                let stopHandlers = localSubscriptions.values
                    .filter { $0.panelID == panelID }
                    .compactMap(\.onStop)
                for handler in stopHandlers { handler() }
                // Direct surface input bypasses the local key callback. Pause
                // queued sends before the shared status can become idle. A
                // direct session's turn runs until the agent reports its
                // end; the session's owner sets the status then.
                if directSession == nil {
                    _ = sessionRuntimeStore.handleLocalInterruptForPanelIfActive(
                        panelID: panelID,
                        kind: .escape,
                        at: Date()
                    )
                }
                result = .accepted
            } else {
                result = .rejected(reason: .surfaceUnavailable)
            }
        }
        ToasttyLog.info(
            "Remote interrupt evaluated",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "origin": origin.logLabel,
                "result": String(describing: result),
            ]
        )
        if result == .accepted {
            broadcastSessionList()
        }
        return result
    }

    /// Reopens a prompt that a Mac draft holds closed, after the remote user
    /// says the Mac composer is empty. Sends nothing to the terminal.
    func performLocalDraftRelease(
        _ request: RemoteConversationLocalDraftReleaseRequest,
        device: RemoteDeviceRecord
    ) -> RemoteConversationLocalDraftReleaseResult {
        performLocalDraftRelease(request, origin: .device(device))
    }

    private func performLocalDraftRelease(
        _ request: RemoteConversationLocalDraftReleaseRequest,
        origin: InputOrigin
    ) -> RemoteConversationLocalDraftReleaseResult {
        let conversationID = request.conversationID
        guard let panelID = panelIDByConversationID[conversationID],
              acceptsInput(from: origin, panelID: panelID) else {
            return .rejected(reason: .notBound)
        }
        // Apply any provider transition the debounced sync has not pushed yet,
        // so a draft the agent already received is not reopened.
        syncCoordinatorAvailability(for: conversationID)
        let previous = coordinator.availability(for: conversationID)
        let result: RemoteConversationLocalDraftReleaseResult
        switch coordinator.releaseLocalDraft(
            for: conversationID,
            expectedDraftEpoch: request.expectedDraftEpoch,
            context: deliveryContext(for: conversationID, panelID: panelID, origin: origin)
        ) {
        case .reject(let reason):
            result = .rejected(reason: reason)
        case .released:
            // A prompt bootstrapped from native ownership checks the session
            // store's own local-input mark at send time.
            sessionRuntimeStore.clearLocalInputForActiveSession(panelID: panelID)
            result = .released
        }
        logCoordinatorAvailabilityTransition(
            for: conversationID,
            source: "remote_draft_release",
            previous: previous
        )
        ToasttyLog.info(
            "Remote local draft release evaluated",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "result": String(describing: result),
            ]
        )
        switch result {
        case .released:
            broadcastSessionList()
            drainSendQueue(for: conversationID)
        case .rejected(.draftChanged), .rejected(.noLocalDraft):
            // The client acted on a stale view; send it the current one now
            // rather than after the next keystroke throttle.
            broadcastSessionList()
        case .rejected:
            break
        }
        return result
    }

    private func drainSendQueues() {
        for conversationID in sendQueue.conversationIDs {
            drainSendQueue(for: conversationID)
        }
    }

    /// Delivers the next queued entry when, and only when, the coordinator
    /// reports an open prompt. One entry per open prompt: delivery consumes
    /// the prompt, and the rest wait for the turn it starts to end.
    private func drainSendQueue(for conversationID: RemoteConversationID) {
        guard isTrackingConversations, let entry = sendQueue.next(for: conversationID) else { return }
        // A device's message waits for a ready listener, as before. The
        // Mac's own message needs none.
        if case .device = entry.origin, isReady == false { return }
        guard case .openPrompt(let epoch) = coordinator.availability(for: conversationID) else { return }
        guard entry.bindingID == epoch.bindingID else {
            expireStaleQueueEntries(for: conversationID, bindingID: epoch.bindingID)
            return
        }
        let origin: InputOrigin
        switch entry.origin {
        case .device(let deviceID):
            guard let device = deviceStore.devices.first(where: {
                $0.id == deviceID && !$0.isRevoked && $0.scopes.contains(.send)
            }) else {
                // The device lost send access since it queued the message.
                if let removed = sendQueue.remove(clientRequestID: entry.clientRequestID, for: conversationID) {
                    discardQueuedEntries([removed])
                }
                logQueueDelivery(entry, for: conversationID, outcome: "device_send_denied")
                noteQueuedSendDropped(entry, for: conversationID)
                broadcastSessionList()
                drainSendQueue(for: conversationID)
                return
            }
            origin = .device(device)
        case .mac:
            // Toastty types the message now. The caller's action was the
            // enqueue, so this delivery is no one's input.
            origin = .mac(byUser: false)
        }
        var request = entry.request
        request.deliveryMode = .prompt
        request.expectedInputEpoch = epoch
        let result = performSend(
            request,
            origin: origin,
            deliveredText: entry.deliveredText,
            recordedDeliveryMode: .queue
        )
        let dropsEntry: Bool
        switch result {
        case .accepted, .uncertain, .duplicate:
            dropsEntry = true
        case .queued:
            // Unreachable: the drained request is a prompt send.
            dropsEntry = false
        case .rejected(let reason):
            switch reason {
            case .sendScopeDenied, .sessionWritesDisabled, .emptyText, .invalidAttachments,
                 .attachmentStorageUnavailable, .queueFull, .notWorking, .turnMismatch, .steerUnavailable:
                // Nothing a later prompt would change.
                dropsEntry = true
            case .notBound, .surfaceUnavailable, .promptNotOpen, .epochMismatch,
                 .localDraftPresent, .pendingInteraction:
                dropsEntry = false
            }
        }
        logQueueDelivery(entry, for: conversationID, outcome: String(describing: result))
        if dropsEntry {
            let removed = sendQueue.remove(clientRequestID: entry.clientRequestID, for: conversationID)
            if case .rejected = result {
                if let removed { discardQueuedEntries([removed]) }
                noteQueuedSendDropped(entry, for: conversationID)
            } else if let removed {
                // A delivered entry's staged files are now the agent's to read.
                releaseQueuedUploads(of: removed)
            }
            broadcastSessionList()
        }
    }

    /// Tells the queuing client that its message left the queue without being
    /// typed, through the same journal receipt a lost echo produces, so the
    /// phone never waits forever on a message the Mac will not deliver.
    private func noteQueuedSendDropped(
        _ entry: RemoteSendQueue.Entry,
        for conversationID: RemoteConversationID
    ) {
        let emitted = projectionStore.noteSendDeliveryUnconfirmed(
            for: conversationID,
            clientRequestID: entry.clientRequestID,
            at: Date()
        )
        broadcastEvents(emitted, for: conversationID)
    }

    /// Drops entries queued against a binding other than the current one.
    /// The agent that a device's message for the coordinator waited for
    /// ended, so the coordinator holds that message in place of a receipt.
    private func expireStaleQueueEntries(for conversationID: RemoteConversationID, bindingID: UUID) {
        let held = holdCoordinatorDeviceMessages(
            sendQueue.entries(for: conversationID).filter { $0.bindingID != bindingID },
            of: conversationID
        )
        let stale = sendQueue.removeAll(for: conversationID, notMatchingBindingID: bindingID)
        guard stale.isEmpty == false else { return }
        discardQueuedEntries(stale)
        for entry in stale {
            guard held.contains(entry.clientRequestID) == false else {
                logQueueDelivery(entry, for: conversationID, outcome: "held_by_coordinator")
                continue
            }
            logQueueDelivery(entry, for: conversationID, outcome: "expired_binding_changed")
            noteQueuedSendDropped(entry, for: conversationID)
        }
        broadcastSessionList()
    }

    /// Removes queued entries that can no longer be delivered, and reports
    /// each one as dropped.
    private func dropQueuedSends(
        where shouldDrop: (RemoteSendQueue.Entry, RemoteConversationID) -> Bool,
        outcome: String
    ) {
        var didDrop = false
        for conversationID in sendQueue.conversationIDs {
            for entry in sendQueue.entries(for: conversationID) where shouldDrop(entry, conversationID) {
                guard let removed = sendQueue.remove(
                    clientRequestID: entry.clientRequestID, for: conversationID
                ) else { continue }
                discardQueuedEntries([removed])
                logQueueDelivery(removed, for: conversationID, outcome: outcome)
                noteQueuedSendDropped(removed, for: conversationID)
                didDrop = true
            }
        }
        if didDrop { broadcastSessionList() }
    }

    private func discardQueuedEntries(_ entries: [RemoteSendQueue.Entry]) {
        for entry in entries {
            guard let staged = stagedAttachmentsByQueuedRequest.removeValue(forKey: .init(entry.request)) else { continue }
            Task { [attachmentStore] in await attachmentStore.discard(staged) }
        }
    }

    /// The entry left the queue, and its staged files stay for now: the
    /// attachment store removes them with its other old uploads.
    private func releaseQueuedUploads(of entry: RemoteSendQueue.Entry) {
        guard let staged = stagedAttachmentsByQueuedRequest.removeValue(forKey: .init(entry.request)) else { return }
        Task { [attachmentStore] in await attachmentStore.release(staged) }
    }

    private func logQueueDelivery(
        _ entry: RemoteSendQueue.Entry,
        for conversationID: RemoteConversationID,
        outcome: String
    ) {
        ToasttyLog.info(
            "Remote queued send evaluated",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "client_request_id": entry.clientRequestID,
                "outcome": outcome,
                "queue_depth": String(sendQueue.entries(for: conversationID).count),
            ]
        )
    }

    private func inputControl(
        for candidate: ConversationCandidate,
        audience: SummaryAudience
    ) -> RemoteConversationInputControl {
        let conversationID = candidate.conversationID
        let turnEpoch = coordinator.turnEpoch(for: conversationID)
        let acceptsWrites = (audience == .mac || sessionWritePolicy.isEnabled(for: conversationID))
            && activeSessionIDByConversationID[conversationID] != nil
        let queue = sendQueue.inputControlQueue(for: conversationID)
        return RemoteConversationInputControl(
            turnEpoch: turnEpoch,
            canQueue: acceptsWrites,
            canSteer: acceptsWrites
                && turnEpoch != nil
                && Self.steerCapableProviders.contains(candidate.provider)
                && coordinator.canSteer(for: conversationID),
            canInterrupt: acceptsWrites && turnEpoch != nil,
            queuedMessages: queue.queuedMessages,
            isQueuePaused: queue.isPaused
        )
    }

    /// Performs a remote send synchronously on the main actor. The gate check
    /// and terminal delivery share this one call, so no epoch can change
    /// between `evaluate` and `markDelivered`.
    func performRemoteSend(
        _ request: RemoteMessageSendRequest,
        device: RemoteDeviceRecord,
        deliveredText: String? = nil,
        staged: RemoteMessageAttachmentStore.Staged? = nil,
        recordedDeliveryMode: RemoteMessageDeliveryMode = .prompt
    ) -> RemoteMessageSendResult {
        // A device chooses its request ID, and can choose the one of a
        // message that waits in the coordinator's own queue. Toastty would
        // then take one for a repeat of the other and lose it. The waiting
        // message stays, and the device learns that its own was not sent.
        if request.conversationID == coordinatorLiveConversationID(),
           let controller = coordinatorQueueController,
           (controller.queuedEntries + controller.pausedEntries).contains(where: { $0.id == request.clientRequestID }) {
            ToasttyLog.info("Refused a device's message with the ID of a waiting one", category: .automation, metadata: [
                "client_request_id": request.clientRequestID,
            ])
            return .rejected(reason: .epochMismatch)
        }
        let result = performSend(
            request,
            origin: .device(device),
            deliveredText: deliveredText,
            staged: staged,
            recordedDeliveryMode: recordedDeliveryMode
        )
        // The user goes on from a cut-off turn of the coordinator with a new
        // message, as from the Mac's chat: its notice has done its work.
        switch result {
        case .accepted, .queued:
            if request.conversationID == coordinatorLiveConversationID() {
                coordinatorQueueController?.dismissCutOffMessage()
            }
        default:
            break
        }
        return result
    }

    /// The one send path for a paired device and for the Mac. The origin
    /// decides which caller checks apply; the queue, steer and prompt-epoch
    /// rules are the same.
    private func performSend(
        _ request: RemoteMessageSendRequest,
        origin: InputOrigin,
        deliveredText: String? = nil,
        staged: RemoteMessageAttachmentStore.Staged? = nil,
        recordedDeliveryMode: RemoteMessageDeliveryMode = .prompt
    ) -> RemoteMessageSendResult {
        guard request.attachments.isEmpty || deliveredText != nil else {
            return .rejected(reason: .invalidAttachments)
        }
        switch request.deliveryMode {
        case .prompt:
            break
        case .queue:
            return enqueueRemoteSend(request, origin: origin, staged: staged)
        case .steer:
            return performRemoteSteer(request, origin: origin, deliveredText: deliveredText)
        }
        let conversationID = request.conversationID
        guard let panelID = panelIDByConversationID[conversationID],
              acceptsInput(from: origin, panelID: panelID) else {
            return .rejected(reason: .notBound)
        }
        if let rejection = bootstrappedAuthorityRejection(
            for: request,
            panelID: panelID
        ) {
            return .rejected(reason: rejection)
        }
        let context = deliveryContext(for: conversationID, panelID: panelID, origin: origin)

        switch coordinator.evaluate(request, context: context) {
        case .duplicate:
            return .duplicate

        case .reject(let reason):
            return .rejected(reason: reason)

        case .accept(let epoch):
            // Deliver through the same automation path as terminal.send-text:
            // paste-oriented text plus a real Return key, which preserves
            // Ghostty bracketed-paste semantics for multi-line input and does
            // not steal the local first responder.
            recordRemoteInput(panelID: panelID, byUserNow: recordedDeliveryMode != .queue && origin.isUserAction)
            // Image paths stay text, or Claude Code drops the Return. The
            // conversation then echoes the text as typed.
            let typedText = AgentPasteText.keepingImagePathsAsText(deliveredText ?? request.text)
            let deliveryStartedAt = Date()
            let delivery = deliverInput(
                typedText,
                clientRequestID: request.clientRequestID,
                deliveryMode: .prompt,
                panelID: panelID
            )
            if delivery != .unavailable {
                recordPromptDelivery(panelID: panelID, at: deliveryStartedAt)
            }
            switch delivery {
            case .unavailable:
                return .rejected(reason: .surfaceUnavailable)
            case .uncertain:
                let previous = coordinator.availability(for: conversationID)
                coordinator.markUncertain(request)
                recordUnconfirmedDelivery(panelID: panelID)
                logCoordinatorAvailabilityTransition(
                    for: conversationID,
                    source: "remote_delivery_uncertain",
                    previous: previous
                )
                recordPendingSend(
                    request, for: conversationID, deliveredText: typedText, startedAt: deliveryStartedAt,
                    deliveryMode: recordedDeliveryMode
                )
                broadcastSessionList()
                return .uncertain
            case .delivered:
                let previous = coordinator.availability(for: conversationID)
                coordinator.markDelivered(request)
                logCoordinatorAvailabilityTransition(
                    for: conversationID,
                    source: "remote_delivery",
                    previous: previous
                )
                recordPendingSend(
                    request,
                    for: conversationID,
                    deliveredText: typedText,
                    startedAt: deliveryStartedAt,
                    deliveryMode: recordedDeliveryMode,
                    consumedPromptEpoch: epoch
                )
                broadcastSessionList()
                return .accepted(epoch: epoch)
            }
        }
    }

    /// Transcript observations normally provide send authority. A prompt
    /// opened from current-launch native ownership needs its own last-moment
    /// checks because the desktop may have changed after the phone rendered
    /// the epoch but before this request reached the host.
    private func bootstrappedAuthorityRejection(
        for request: RemoteMessageSendRequest,
        panelID: UUID
    ) -> RemoteMessageRejectionReason? {
        let conversationID = request.conversationID
        guard let authority = bootstrappedPromptAuthorityByConversationID[conversationID],
              authority.inputEpoch == request.expectedInputEpoch else {
            return nil
        }
        guard activeSessionIDByConversationID[conversationID] == authority.managedSessionID,
              let activeSession = sessionRuntimeStore.sessionRegistry.activeSession(
                  sessionID: authority.managedSessionID
              ),
              activeSession.panelID == panelID,
              activeSession.agent == authority.confirmation.agent,
              sessionRuntimeStore.nativeSessionBindingConfirmation(
                  for: authority.managedSessionID
              ) == authority.confirmation else {
            return .notBound
        }
        guard let statusKind = activeSession.status?.kind,
              statusKind == .idle || statusKind == .ready else {
            return .promptNotOpen
        }
        guard sessionRuntimeStore.isNativeSessionBindingInputClean(
            authority.confirmation
        ) else {
            return .localDraftPresent
        }
        guard let projector = projectionStore.projectorState(for: conversationID),
              projector.inputAvailability == .openPrompt(epoch: authority.inputEpoch) else {
            return .promptNotOpen
        }
        return nil
    }

    /// Records a local keyboard/paste/menu event on a panel so the coordinator
    /// invalidates any open remote epoch synchronously. The resulting network
    /// update is coalesced onto a later main-actor turn so summary construction
    /// and JSON encoding never run inside the terminal input call stack.
    @discardableResult
    func noteLocalInput(panelID: UUID, kind: TerminalLocalInputKind = .key) -> Bool {
        // The agent of a direct session does not read this terminal, so
        // nothing typed here is a draft of a message for it.
        guard directSession(forPanel: panelID) == nil else { return false }
        let conversationID = conversationIDByPanelID[panelID]
        // Arrow, Return and Escape keys that Claude uses to operate a known
        // Coordinator dialog are not edits to its composer. Leave any
        // existing draft protected and still pass the key to the terminal.
        if store.state.coordinator?.panelID == panelID,
           sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.agent == .claude,
           terminalRuntimeRegistry.isClaudeDialogInput(panelID: panelID, kind: kind) {
            return false
        }
        // Only the first unbound Ctrl+C at a provider prompt can be ignored.
        // Another press may exit the agent. Remember presses in a draft too,
        // and do not reset this on Release (it does not send an agent key).
        if kind == .controlC, let conversationID,
           let projector = projectionStore.projectorState(for: conversationID),
           projector.provider == .claude,
           case .openPrompt(let epoch) = projector.inputAvailability {
            let alreadyPressed = controlCPromptEpochByConversationID[conversationID] == epoch
            controlCPromptEpochByConversationID[conversationID] = epoch
            if !alreadyPressed, case .openPrompt = coordinator.availability(for: conversationID) {
                sessionRuntimeStore.acknowledgePresentedProgramStatusResults(panelID: panelID)
                ToasttyLog.info("First Ctrl+C left the open prompt unchanged", category: .automation, metadata: [
                    "conversation_id": conversationID.rawValue.uuidString,
                ])
                return false
            }
        }
        // Record this here as well as through the registry's lifecycle tracker
        // so direct adapter callbacks share the same fail-closed contract.
        // The store uses an idempotent set.
        sessionRuntimeStore.noteLocalInputForActiveSession(panelID: panelID)
        guard let conversationID else { return true }
        promptStabilizationWorkByConversationID
            .removeValue(forKey: conversationID)?
            .task.cancel()
        _ = projectionStore.cancelPromptStabilization(for: conversationID)
        let previous = coordinator.availability(for: conversationID)
        let couldSteer = coordinator.canSteer(for: conversationID)
        coordinator.noteLocalInput(for: conversationID)
        if case .localDraft = previous {
            // Each keystroke in a draft advances its epoch; publish it
            // throttled and skip the per-keystroke transition log.
            scheduleLocalDraftEpochBroadcast()
        } else {
            logCoordinatorAvailabilityTransition(
                for: conversationID,
                source: "local_terminal_input:\(kind.rawValue)",
                previous: previous
            )
        }
        if couldSteer && !coordinator.canSteer(for: conversationID) {
            ToasttyLog.info("Local input marked the running turn", category: .automation, metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "source": kind.rawValue,
            ])
        }
        if previous.allowsRemoteSend || couldSteer != coordinator.canSteer(for: conversationID) {
            scheduleSessionListBroadcast()
        }
        return true
    }

    /// Each keystroke in a Mac draft advances its epoch, and a remote release
    /// must name the current one. Publish the epoch at most once per interval
    /// rather than once per keystroke; the trailing publish always carries the
    /// epoch after the last keystroke.
    private func scheduleLocalDraftEpochBroadcast() {
        guard isTrackingConversations, localDraftEpochBroadcastTask == nil else { return }
        localDraftEpochBroadcastTask = Task { @MainActor [weak self] in
            guard let interval = self?.localDraftEpochBroadcastInterval else { return }
            try? await Task.sleep(for: interval)
            guard let self, Task.isCancelled == false else { return }
            self.localDraftEpochBroadcastTask = nil
            guard self.isTrackingConversations else { return }
            self.broadcastSessionList()
        }
    }

    /// Sends the session list when the task board a client sees changed.
    /// A board change often repeats one the session list already carried,
    /// such as a pull request answer that did not change its state.
    private func scheduleTaskBoardBroadcast() {
        guard isEnabled, taskBoardBroadcastTask == nil else { return }
        taskBoardBroadcastTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, Task.isCancelled == false else { return }
            self.taskBoardBroadcastTask = nil
            guard self.isEnabled, self.enabledTaskItems().map({ self.makeTaskBoard(items: $0) }) != self.lastBroadcastTaskBoard else { return }
            self.scheduleSessionListBroadcast()
        }
    }

    private func scheduleSessionListBroadcast() {
        guard isTrackingConversations, sessionListBroadcastTask == nil else { return }
        sessionListBroadcastTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, Task.isCancelled == false else { return }
            self.sessionListBroadcastTask = nil
            guard self.isTrackingConversations else { return }
            self.broadcastSessionList()
        }
    }

    private func recordPendingSend(
        _ request: RemoteMessageSendRequest,
        for conversationID: RemoteConversationID,
        deliveredText: String? = nil,
        startedAt: Date,
        confirmationTimeout: Duration? = nil,
        deliveryMode: RemoteMessageDeliveryMode = .prompt,
        consumedPromptEpoch: RemoteInputEpoch? = nil
    ) {
        precondition(request.conversationID == conversationID)
        if conversationID == store.state.coordinator?.panelID.flatMap({ conversationIDByPanelID[$0] }) {
            noteCoordinatorTypedReply(deliveredText ?? request.text)
        }
        let confirmationTimeout = confirmationTimeout ?? sendConfirmationTimeout
        // Claude's file timestamps share the local clock at millisecond
        // precision. The resumed prompt can open while its file still replays
        // earlier user messages. Only input recorded after delivery began can
        // settle this send.
        pendingSendCorrelator.record(
            request, deliveredText: deliveredText, deliveryMode: deliveryMode,
            earliestEchoAt: startedAt.addingTimeInterval(-0.001)
        )
        let clientRequestID = request.clientRequestID
        let key = PendingSendConfirmationKey(
            conversationID: conversationID,
            clientRequestID: clientRequestID
        )
        pendingSendConfirmationWork.removeValue(forKey: key)?.task.cancel()
        let acceptedAt = Date()
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: confirmationTimeout)
                guard Task.isCancelled == false else { return }
                if let extraWait = self?.codexTurnConfirmationExtension(for: key) {
                    try await Task.sleep(for: extraWait)
                    guard Task.isCancelled == false else { return }
                }
            } catch {
                return
            }
            self?.expireUnconfirmedSend(key, allowingLateEcho: true)
        }
        pendingSendConfirmationWork[key] = PendingSendConfirmationWork(
            acceptedAt: acceptedAt,
            task: task,
            consumedPromptEpoch: consumedPromptEpoch
        )
    }

    /// Returns how much longer to wait when the normal deadline passes while
    /// a Codex turn that started after the send is still running and the
    /// send can still match its user message.
    private func codexTurnConfirmationExtension(for key: PendingSendConfirmationKey) -> Duration? {
        guard isTrackingConversations,
              var work = pendingSendConfirmationWork[key],
              let turnID = work.runningCodexTurnID,
              pendingSendCorrelator.contains(clientRequestID: key.clientRequestID, for: key.conversationID) else {
            return nil
        }
        let remaining = codexTurnConfirmationTimeout - .seconds(Date().timeIntervalSince(work.acceptedAt))
        guard remaining > .zero else { return nil }
        work.isWaitingForCodexTurn = true
        pendingSendConfirmationWork[key] = work
        ToasttyLog.info(
            "Remote send confirmation is waiting for the started Codex turn",
            category: .automation,
            metadata: [
                "conversation_id": key.conversationID.rawValue.uuidString,
                "turn_id": turnID ?? "unknown",
            ]
        )
        return remaining
    }

    /// Reports the send unconfirmed. When only the deadline passed, a late
    /// echo may still confirm it.
    private func expireUnconfirmedSend(_ key: PendingSendConfirmationKey, allowingLateEcho: Bool) {
        guard isTrackingConversations,
              let work = pendingSendConfirmationWork.removeValue(forKey: key) else {
            return
        }
        work.task.cancel()
        let conversationID = key.conversationID
        // Codex records a send's message within a turn, and a turn that ends
        // without it settles the send (see `trackCodexTurn`), so only other
        // providers keep an expired send matchable.
        if allowingLateEcho, projectionStore.projectorState(for: conversationID)?.provider != .codex {
            pendingSendCorrelator.expire(clientRequestID: key.clientRequestID, for: conversationID)
        } else {
            pendingSendCorrelator.discard(clientRequestID: key.clientRequestID, for: conversationID)
        }
        let emitted = projectionStore.noteSendDeliveryUnconfirmed(
            for: conversationID,
            clientRequestID: key.clientRequestID,
            at: Date()
        )
        if emitted.isEmpty == false {
            let latencyMs = max(0, Int(Date().timeIntervalSince(work.acceptedAt) * 1_000))
            ToasttyLog.warning(
                "Remote send was not confirmed by the provider transcript",
                category: .automation,
                metadata: [
                    "conversation_id": conversationID.rawValue.uuidString,
                    "latency_ms": String(latencyMs),
                    "waited_for_codex_turn": String(work.isWaitingForCodexTurn),
                ]
            )
            broadcastEvents(emitted, for: conversationID)
        }
        // Only the deadline's own expiry means that no turn was seen. The
        // other callers settle a send whose Codex turn ran.
        if allowingLateEcho, let consumedEpoch = work.consumedPromptEpoch {
            reopenPromptAfterLostSend(consumedEpoch: consumedEpoch, for: conversationID)
        }
    }

    /// A delivered send starts a turn, and the end of that turn opens the
    /// next prompt. When the send's deadline passes and the provider showed
    /// no turn, nothing else would open the prompt: every later message,
    /// from the Mac or a phone, would wait for good. Open the prompt under a
    /// new epoch instead, so the next message can be typed.
    ///
    /// This happens only while the provider still shows the prompt that the
    /// send consumed and the agent's session is at rest. A turn that started
    /// late closes the new prompt as any turn does. The lost message stays
    /// processed: Toastty never types it a second time. Toastty cannot read
    /// the agent's composer, so text that the agent kept there is submitted
    /// with the next message.
    private func reopenPromptAfterLostSend(
        consumedEpoch: RemoteInputEpoch,
        for conversationID: RemoteConversationID
    ) {
        guard projectionStore.projectorState(for: conversationID)?.inputAvailability
                == .openPrompt(epoch: consumedEpoch),
              let sessionID = activeSessionIDByConversationID[conversationID],
              let session = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID) else {
            return
        }
        // The agent's status can report a turn before the conversation does.
        switch session.status?.kind {
        case .working, .needsApproval:
            return
        case .idle, .ready, .error, nil:
            break
        }
        let emitted = projectionStore.reopenPromptAfterLostSend(
            for: conversationID,
            expectedEpoch: consumedEpoch,
            at: Date()
        )
        guard emitted.isEmpty == false,
              case .openPrompt(let reopenedEpoch)? = projectionStore.projectorState(for: conversationID)?.inputAvailability else {
            return
        }
        // A prompt opened from the native binding keeps its send-time checks.
        if bootstrappedPromptAuthorityByConversationID[conversationID]?.inputEpoch == consumedEpoch {
            bootstrappedPromptAuthorityByConversationID[conversationID]?.inputEpoch = reopenedEpoch
        }
        syncCoordinatorAvailability(for: conversationID)
        ToasttyLog.warning(
            "Opened the prompt again after a send that started no turn",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "session_id": sessionID,
            ]
        )
        broadcastEvents(emitted, for: conversationID)
        drainSendQueue(for: conversationID)
    }

    /// Codex starts a turn before it records the turn's user message. Track a
    /// turn that starts after a pending send so the send's deadline can wait
    /// for it, and settle a send that was waiting once that turn ends without
    /// its message. Other providers report the turn start with or after the
    /// user message, so a missing message there is already a mismatch.
    private func trackCodexTurn(
        _ observation: ProviderTranscriptObservation,
        for conversationID: RemoteConversationID
    ) {
        guard observation.mayAuthorizeCurrentRuntime else { return }
        switch observation.payload {
        case .turnStarted(let turnID):
            // A start recorded before the send was delivered belongs to an
            // earlier turn. The margin covers the transcript's millisecond
            // timestamps and the delivery call itself.
            for (key, work) in pendingSendConfirmationWork
            where key.conversationID == conversationID
                && observation.timestamp >= work.acceptedAt.addingTimeInterval(-1) {
                pendingSendConfirmationWork[key]?.runningCodexTurnID = .some(turnID)
            }
        case .turnEnded(let endedTurnID, _):
            for (key, work) in pendingSendConfirmationWork where key.conversationID == conversationID {
                guard let runningTurnID = work.runningCodexTurnID else { continue }
                if let runningTurnID, let endedTurnID, runningTurnID != endedTurnID {
                    continue
                }
                if work.isWaitingForCodexTurn {
                    expireUnconfirmedSend(key, allowingLateEcho: false)
                } else {
                    pendingSendConfirmationWork[key]?.runningCodexTurnID = nil
                }
            }
        default:
            break
        }
    }

    /// A send waiting for a Codex turn can confirm only through its
    /// correlation entry. Once a different user message consumed it, or the
    /// transcript binding discarded it, settle the send now instead of at the
    /// turn's end or the time limit.
    private func expireCodexTurnWaitsWithoutCorrelation(for conversationID: RemoteConversationID) {
        for (key, work) in pendingSendConfirmationWork
        where key.conversationID == conversationID
            && work.isWaitingForCodexTurn
            && pendingSendCorrelator.contains(clientRequestID: key.clientRequestID, for: conversationID) == false {
            expireUnconfirmedSend(key, allowingLateEcho: false)
        }
    }

    private func discardPendingSendCorrelation(for conversationID: RemoteConversationID) {
        pendingSendCorrelator.discard(for: conversationID)
        expireCodexTurnWaitsWithoutCorrelation(for: conversationID)
    }

    /// Stamps origin=.remote and the clientRequestID onto the confirming user
    /// message for any pending send whose text matches, oldest first. Best
    /// effort: after a restart the pending map is gone and a rebuilt message
    /// reverts to origin=.unknown, which is acceptable runtime enrichment.
    private func stampPendingSends(
        _ observations: [ProviderTranscriptObservation],
        for conversationID: RemoteConversationID,
        usesClaudeFileTimestamps: Bool = false
    ) -> [ProviderTranscriptObservation] {
        if let sessionID = activeSessionIDByConversationID[conversationID],
           let panelID = panelIDByConversationID[conversationID] {
            sessionRuntimeStore.reconcileClaudeQuestionTranscript(observations, sessionID: sessionID, panelID: panelID)
        }
        let tracksCodexTurns = projectionStore.projectorState(for: conversationID)?.provider == .codex
        var stamped: [ProviderTranscriptObservation] = []
        stamped.reserveCapacity(observations.count)
        // One observation at a time, in transcript order: a Codex turn that
        // ends without the send must settle it before a later user message in
        // the same batch can match it.
        for observation in observations {
            let observation = pendingSendCorrelator.stamp(
                [observation], for: conversationID, usesClaudeFileTimestamps: usesClaudeFileTimestamps
            )[0]
            stamped.append(observation)
            if case .transcript(.userMessage(let payload)) = observation.payload {
                var submittedOnMac = true
                if let clientRequestID = payload.clientRequestID {
                    let confirmedInTime = confirmPendingSend(
                        conversationID: conversationID,
                        clientRequestID: clientRequestID
                    )
                    // A late steer came from the provider's own input queue,
                    // so it says nothing about the Mac composer.
                    submittedOnMac = confirmedInTime == false && payload.deliveryMode != .steer
                }
                // The Mac user submitted what they typed, or a prompt send
                // confirmed after its deadline waited in the provider's prompt
                // until something, usually the Mac user's Return, submitted
                // it. The running turn no longer holds a local draft that a
                // steer or the next prompt must avoid.
                if submittedOnMac, observation.mayAuthorizeCurrentRuntime {
                    coordinator.noteLocalDraftSubmitted(for: conversationID)
                }
            }
            if tracksCodexTurns {
                trackCodexTurn(observation, for: conversationID)
            }
        }
        if tracksCodexTurns {
            expireCodexTurnWaitsWithoutCorrelation(for: conversationID)
        }
        return stamped
    }

    /// Returns whether the send was still within its deadline. A later
    /// confirmation corrects the earlier unconfirmed report on the phone.
    private func confirmPendingSend(
        conversationID: RemoteConversationID,
        clientRequestID: String
    ) -> Bool {
        let key = PendingSendConfirmationKey(
            conversationID: conversationID,
            clientRequestID: clientRequestID
        )
        guard let work = pendingSendConfirmationWork.removeValue(forKey: key) else {
            ToasttyLog.info(
                "Remote send confirmed by provider transcript after it was reported unconfirmed",
                category: .automation,
                metadata: ["conversation_id": conversationID.rawValue.uuidString]
            )
            return false
        }
        work.task.cancel()
        let latencyMs = max(0, Int(Date().timeIntervalSince(work.acceptedAt) * 1_000))
        ToasttyLog.info(
            "Remote send confirmed by provider transcript",
            category: .automation,
            metadata: [
                "conversation_id": conversationID.rawValue.uuidString,
                "latency_ms": String(latencyMs),
            ]
        )
        return true
    }

    private func cancelPendingSendConfirmations(for conversationID: RemoteConversationID) {
        let keys = pendingSendConfirmationWork.keys.filter {
            $0.conversationID == conversationID
        }
        for key in keys {
            pendingSendConfirmationWork.removeValue(forKey: key)?.task.cancel()
        }
    }

    // MARK: - Per-session write controls

    func isSessionWriteEnabled(_ conversationID: RemoteConversationID) -> Bool {
        sessionWritePolicy.isEnabled(for: conversationID)
    }

    func setSessionWriteEnabled(_ enabled: Bool, for conversationID: RemoteConversationID) {
        guard sessionWritePolicy.setEnabled(enabled, for: conversationID) else { return }
        auditLog.record(RemoteAccessAuditEntry(
            at: Date(),
            action: .sessionWritesChanged,
            detail: enabled ? "enabled" : "disabled"
        ))
        broadcastSessionList()
    }

    // MARK: - Session start

    func sessionStartOptions(
        _ request: RemoteSessionStartOptionsRequest,
        device: RemoteDeviceRecord
    ) -> RemoteSessionStartOptionsResponse {
        sessionStarter?.options(for: request, device: device)
            ?? RemoteSessionStartOptionsResponse(
                permission: RemoteGatewayRequestHandler.sessionStartPermission(for: device),
                workspace: .notFound
            )
    }

    func taskCreateOptions(
        _ request: RemoteTaskCreateOptionsRequest,
        device: RemoteDeviceRecord
    ) -> RemoteTaskCreateOptionsResponse {
        guard var response = taskCreator?.options(device: device) else {
            return RemoteTaskCreateOptionsResponse(
                permission: RemoteGatewayRequestHandler.sessionStartPermission(for: device)
            )
        }
        // The New Task sheet sends to the coordinator while one exists.
        response.coordinator = coordinatorSender?.state()
        return response
    }

    /// Models that this provider's listed sessions report, most recently
    /// active first, without repeats. Sessions report a model only while
    /// remote access is on.
    func recentModels(for provider: AgentKind) -> [String] {
        var seen: Set<String> = []
        return buildConversationSummaries()
            .filter { $0.provider == provider }
            .sorted { $0.updatedAt > $1.updatedAt }
            .compactMap { $0.executionProfile?.modelIdentifier }
            // Only values a start request would accept back.
            .filter {
                RemoteSessionStartPolicy.isValidSelectionValue(
                    $0, maximumLength: RemoteSessionStartPolicy.maximumModelLength
                )
            }
            .filter { seen.insert($0).inserted }
    }

    func setDeviceSessionStart(_ enabled: Bool, for deviceID: UUID) {
        guard let device = deviceStore.devices.first(where: { $0.id == deviceID }),
              device.isRevoked == false else { return }
        do {
            guard try deviceStore.setSessionStartDisabled(enabled == false, forDevice: deviceID) else { return }
        } catch {
            reportDeviceManagementFailure("Could not update device permissions", error: error)
            return
        }
        auditLog.record(RemoteAccessAuditEntry(
            at: Date(),
            action: .deviceScopesChanged,
            deviceID: deviceID,
            detail: enabled ? "start_enabled" : "start_disabled"
        ))
        deviceManagementError = nil
        refreshDevices()
    }

    func setDevicePermissionApproval(_ enabled: Bool, for deviceID: UUID) {
        guard let device = deviceStore.devices.first(where: { $0.id == deviceID }),
              device.isRevoked == false else { return }
        do {
            guard try deviceStore.setPermissionApprovalEnabled(enabled, forDevice: deviceID) else { return }
        } catch {
            reportDeviceManagementFailure("Could not update device permissions", error: error)
            return
        }
        auditLog.record(RemoteAccessAuditEntry(
            at: Date(),
            action: .deviceScopesChanged,
            deviceID: deviceID,
            detail: enabled ? "approve_enabled" : "approve_disabled"
        ))
        deviceManagementError = nil
        refreshDevices()
    }

    func setDeviceTaskActions(_ enabled: Bool, for deviceID: UUID) {
        guard let device = deviceStore.devices.first(where: { $0.id == deviceID }),
              device.isRevoked == false else { return }
        do {
            guard try deviceStore.setTaskActionsEnabled(enabled, forDevice: deviceID) else { return }
        } catch {
            reportDeviceManagementFailure("Could not update device permissions", error: error)
            return
        }
        auditLog.record(RemoteAccessAuditEntry(
            at: Date(),
            action: .deviceScopesChanged,
            deviceID: deviceID,
            detail: enabled ? "task_actions_enabled" : "task_actions_disabled"
        ))
        deviceManagementError = nil
        refreshDevices()
    }

    func setDeviceSendScope(_ enabled: Bool, for deviceID: UUID) {
        guard let device = deviceStore.devices.first(where: { $0.id == deviceID }),
              device.isRevoked == false else { return }
        var scopes = device.scopes
        if enabled {
            scopes.insert(.send)
        } else {
            scopes.remove(.send)
        }
        do {
            guard try deviceStore.setScopes(scopes, forDevice: deviceID) else { return }
        } catch {
            reportDeviceManagementFailure("Could not update device permissions", error: error)
            return
        }
        auditLog.record(RemoteAccessAuditEntry(
            at: Date(),
            action: .deviceScopesChanged,
            deviceID: deviceID,
            detail: enabled ? "send_enabled" : "send_disabled"
        ))
        deviceManagementError = nil
        refreshDevices()
    }

    private func reportDeviceManagementFailure(_ message: String, error _: Error) {
        deviceManagementError = "\(message). Try again."
        ToasttyLog.error(
            message,
            category: .automation
        )
    }

    // MARK: - Configuration

    private func refreshHandlerConfiguration() {
        var origins: Set<String> = [
            "http://127.0.0.1:\(port)",
            "http://localhost:\(port)",
        ]
        if tailnetOrigin.isEmpty == false {
            var normalized = tailnetOrigin
            if normalized.hasSuffix("/") {
                normalized = String(normalized.dropLast())
            }
            if normalized.contains("://") == false {
                normalized = "https://" + normalized
            }
            origins.insert(normalized)
        }
        if let canonicalOrigin = publicGatewayURL?.absoluteString {
            origins.insert(canonicalOrigin)
        }
        handler.updateConfiguration(RemoteGatewayConfiguration(
            allowedOrigins: origins,
            staticResources: Self.loadWebClientResources(),
            pushConfiguration: pushConfiguration
        ))
    }

    /// The configured Tailscale Serve origin is the only authority for native
    /// QR payloads. Never derive it from the loopback listener or an inbound
    /// Host header, either of which a local process can control.
    var publicGatewayURL: URL? {
        Self.publicGatewayURL(from: tailnetOrigin)
    }

    nonisolated static func publicGatewayURL(from configuredOrigin: String) -> URL? {
        let trimmed = configuredOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard var components = URLComponents(string: candidate),
              components.scheme?.lowercased() == "https",
              let rawHost = components.host,
              rawHost.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            return nil
        }
        let host = rawHost.lowercased()
        guard host != "ts.net", host.hasSuffix(".ts.net") else { return nil }
        components.scheme = "https"
        components.host = host
        if components.port == 443 { components.port = nil }
        components.path = ""
        return components.url
    }

    static func loadWebClientResources(bundle: Bundle = .main) -> [String: RemoteGatewayStaticResource] {
        guard let clientDirectory = bundle.resourceURL?
            .appending(path: "RemoteWebClient", directoryHint: .isDirectory) else {
            return [:]
        }
        let contentTypesByExtension = [
            "html": "text/html; charset=utf-8",
            "js": "text/javascript; charset=utf-8",
            "css": "text/css; charset=utf-8",
            "svg": "image/svg+xml",
        ]
        var resources: [String: RemoteGatewayStaticResource] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: clientDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        for file in files {
            guard let contentType = contentTypesByExtension[file.pathExtension.lowercased()],
                  let data = try? Data(contentsOf: file) else {
                continue
            }
            resources["/\(file.lastPathComponent)"] = RemoteGatewayStaticResource(
                contentType: contentType,
                data: data
            )
        }
        return resources
    }
}

// MARK: - In-app conversation access

extension RemoteAccessService: LocalConversationAccess {
    func inputAvailability(panelID: UUID, sessionID: String) -> RemoteInputAvailability? {
        guard let conversationID = conversationIDByPanelID[panelID],
              activeSessionIDByConversationID[conversationID] == sessionID else {
            return nil
        }
        return coordinator.availability(for: conversationID)
    }

    func subscribeToConversation(inPanel panelID: UUID) -> any LocalConversationSubscription {
        let id = UUID()
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        localSubscriptions[id] = LocalSubscriptionState(panelID: panelID, changes: continuation)
        // The gateway already tracks every panel. With it off, this
        // subscription is what makes the panel tracked.
        if isEnabled == false {
            beginConversationTracking()
            syncConversations()
        }
        localSubscriptions[id]?.publishedSummary = localSummary(
            forPanel: panelID, in: scanConversationCandidates(mintingIDs: false)
        )
        return ServiceConversationSubscription(service: self, id: id, panelID: panelID, changes: changes)
    }

    fileprivate func cancelLocalSubscription(_ id: UUID) {
        guard let removed = localSubscriptions.removeValue(forKey: id) else { return }
        removed.changes.finish()
        let panelID = removed.panelID
        guard localSubscriptions.values.contains(where: { $0.panelID == panelID }) == false else { return }
        // Nothing on the Mac holds the panel now, so a message the Mac
        // queued for it must not be typed later.
        dropQueuedSends(where: { entry, conversationID in
            entry.origin == .mac && self.panelIDByConversationID[conversationID] == panelID
        }, outcome: "subscription_cancelled")
        guard isEnabled == false else { return }
        if isTrackingConversations {
            // Other subscribers remain. The sync stops tracking this panel.
            syncConversations()
        } else {
            endConversationTracking()
        }
    }

    fileprivate func localConversationID(subscriptionID: UUID) -> RemoteConversationID? {
        guard let panelID = localSubscriptions[subscriptionID]?.panelID else { return nil }
        return conversationIDByPanelID[panelID]
    }

    fileprivate func localFollowedSince(subscriptionID: UUID) -> Date? {
        guard let panelID = localSubscriptions[subscriptionID]?.panelID else { return nil }
        return followedSince(panelID: panelID)
    }

    func followedSince(panelID: UUID) -> Date? {
        let subscribed = localSubscriptions.values.filter { $0.panelID == panelID }.map(\.since)
        return (subscribed + [gatewayFollowsPanelsSince].compactMap { $0 }).min()
    }

    fileprivate func transcriptReadID(subscriptionID: UUID) -> UUID? {
        guard let conversationID = localConversationID(subscriptionID: subscriptionID) else { return nil }
        return tailersByConversationID[conversationID]?.id
    }

    fileprivate func cardMessages(subscriptionID: UUID) -> [ConversationEvent] {
        localConversationID(subscriptionID: subscriptionID).map { projectionStore.cardMessages(for: $0) } ?? []
    }

    fileprivate func verifiedPage(subscriptionID: UUID) -> CoordinatorTranscriptPage? {
        guard let id = localConversationID(subscriptionID: subscriptionID) else { return nil }
        return tailersByConversationID[id]?.verifiedPage
    }

    fileprivate func isReadingInitialTranscript(subscriptionID: UUID) -> Bool {
        guard let conversationID = localConversationID(subscriptionID: subscriptionID) else { return false }
        return tailersByConversationID[conversationID]?.isReadingInitialContent ?? false
    }

    fileprivate func awaitsSendConfirmation(clientRequestID: String, subscriptionID: UUID) -> Bool {
        guard let conversationID = localConversationID(subscriptionID: subscriptionID) else { return false }
        return pendingSendConfirmationWork[.init(
            conversationID: conversationID, clientRequestID: clientRequestID
        )] != nil
    }

    fileprivate func localSnapshot(subscriptionID: UUID, at date: Date) -> RemoteConversationSnapshot? {
        guard let panelID = localSubscriptions[subscriptionID]?.panelID,
              let summary = localSummary(
                  forPanel: panelID, in: scanConversationCandidates(mintingIDs: false)
              ) else { return nil }
        guard var snapshot = projectionStore.conversationSnapshot(for: summary.conversationID, at: date) else {
            return RemoteConversationSnapshot(summary: summary, pendingInteractions: [])
        }
        snapshot.summary = summary
        return snapshot
    }

    fileprivate func localEvents(
        subscriptionID: UUID,
        after cursor: ConversationEventCursor?,
        limit: Int
    ) -> ConversationEventPageOutcome {
        guard let conversationID = localConversationID(subscriptionID: subscriptionID) else {
            return .conversationNotFound
        }
        return projectionStore.conversationEvents(for: conversationID, after: cursor, limit: limit)
    }

    fileprivate func localEvents(
        subscriptionID: UUID,
        before cursor: ConversationEventBackwardCursor?,
        limit: Int
    ) -> ConversationEventPageOutcome {
        guard let conversationID = localConversationID(subscriptionID: subscriptionID) else {
            return .conversationNotFound
        }
        return projectionStore.conversationEvents(for: conversationID, before: cursor, limit: limit)
    }

    /// The only place that gives a send the Mac as its origin. It is
    /// reachable through a subscription object alone, so only code in this
    /// process can call it.
    fileprivate func sendLocal(
        _ request: RemoteMessageSendRequest,
        subscriptionID: UUID,
        byUser: Bool
    ) -> RemoteMessageSendResult {
        let result: RemoteMessageSendResult
        if let panelID = localSubscriptions[subscriptionID]?.panelID,
           panelIDByConversationID[request.conversationID] == panelID {
            result = performSend(request, origin: .mac(byUser: byUser))
        } else {
            // The subscription ended, or the request names the conversation
            // of a panel this subscription does not hold.
            result = .rejected(reason: .notBound)
        }
        ToasttyLog.info(
            "Local conversation send evaluated",
            category: .automation,
            metadata: [
                "conversation_id": request.conversationID.rawValue.uuidString,
                "client_request_id": request.clientRequestID,
                "delivery_mode": request.deliveryMode.rawValue,
                "by_user": String(byUser),
                "gateway_enabled": String(isEnabled),
                "result": String(describing: result),
            ]
        )
        return result
    }

    /// Stops the running turn for an in-app caller, under the turn check of
    /// a phone's Stop. Like `sendLocal`, it needs a live subscription that
    /// holds the panel of the request's conversation.
    fileprivate func interruptLocal(
        _ request: RemoteConversationInterruptRequest,
        subscriptionID: UUID
    ) -> RemoteConversationInterruptResult {
        guard let panelID = localSubscriptions[subscriptionID]?.panelID,
              panelIDByConversationID[request.conversationID] == panelID else {
            return .rejected(reason: .notBound)
        }
        return performInterrupt(request, origin: .mac(byUser: true))
    }

    fileprivate func answerLocalQuestion(
        _ request: RemoteQuestionAnswerRequest,
        subscriptionID: UUID
    ) -> RemoteQuestionAnswerResult {
        guard localConversationID(subscriptionID: subscriptionID) == request.conversationID else {
            return .rejected(reason: .notBound)
        }
        return submitQuestionAnswer(request, origin: .local)
    }

    fileprivate func localStopHandler(subscriptionID: UUID) -> (@MainActor () -> Void)? {
        localSubscriptions[subscriptionID]?.onStop
    }

    fileprivate func setLocalStopHandler(_ handler: (@MainActor () -> Void)?, subscriptionID: UUID) {
        localSubscriptions[subscriptionID]?.onStop = handler
    }

    /// Reopens a prompt that a draft in the terminal holds closed, for an
    /// in-app caller. Nothing is typed.
    fileprivate func releaseLocalDraftLocal(
        _ request: RemoteConversationLocalDraftReleaseRequest,
        subscriptionID: UUID
    ) -> RemoteConversationLocalDraftReleaseResult {
        guard let panelID = localSubscriptions[subscriptionID]?.panelID,
              panelIDByConversationID[request.conversationID] == panelID else {
            return .rejected(reason: .notBound)
        }
        return performLocalDraftRelease(request, origin: .mac(byUser: true))
    }
}

/// The subscription a caller holds. It forwards to the service, which
/// refuses every call once the subscription is cancelled.
@MainActor
private final class ServiceConversationSubscription: LocalConversationSubscription {
    let panelID: UUID
    let changes: AsyncStream<Void>
    private let id: UUID
    private weak var service: RemoteAccessService?

    init(service: RemoteAccessService, id: UUID, panelID: UUID, changes: AsyncStream<Void>) {
        self.service = service
        self.id = id
        self.panelID = panelID
        self.changes = changes
    }

    // A subscription that is released without `cancel()` must not keep the
    // panel tracked.
    deinit {
        Task { @MainActor [service, id] in
            service?.cancelLocalSubscription(id)
        }
    }

    var conversationID: RemoteConversationID? {
        service?.localConversationID(subscriptionID: id)
    }

    var followedSince: Date? {
        service?.localFollowedSince(subscriptionID: id)
    }

    var transcriptReadID: UUID? {
        service?.transcriptReadID(subscriptionID: id)
    }

    var verifiedInitialPage: CoordinatorTranscriptPage? { service?.verifiedPage(subscriptionID: id) }

    var cardMessages: [ConversationEvent] { service?.cardMessages(subscriptionID: id) ?? [] }

    var typedReplies: [String] { service?.coordinatorTypedRepliesNow() ?? [] }

    var isReadingInitialTranscript: Bool {
        service?.isReadingInitialTranscript(subscriptionID: id) ?? false
    }

    func awaitsSendConfirmation(clientRequestID: String) -> Bool {
        service?.awaitsSendConfirmation(clientRequestID: clientRequestID, subscriptionID: id) ?? false
    }

    func snapshot(at date: Date) -> RemoteConversationSnapshot? {
        service?.localSnapshot(subscriptionID: id, at: date)
    }

    func events(after cursor: ConversationEventCursor?, limit: Int) -> ConversationEventPageOutcome {
        service?.localEvents(subscriptionID: id, after: cursor, limit: limit) ?? .conversationNotFound
    }

    func events(before cursor: ConversationEventBackwardCursor?, limit: Int) -> ConversationEventPageOutcome {
        service?.localEvents(subscriptionID: id, before: cursor, limit: limit) ?? .conversationNotFound
    }

    func send(_ request: RemoteMessageSendRequest, byUser: Bool) -> RemoteMessageSendResult {
        service?.sendLocal(request, subscriptionID: id, byUser: byUser) ?? .rejected(reason: .notBound)
    }

    func interrupt(_ request: RemoteConversationInterruptRequest) -> RemoteConversationInterruptResult {
        service?.interruptLocal(request, subscriptionID: id) ?? .rejected(reason: .notBound)
    }

    func answerQuestion(_ request: RemoteQuestionAnswerRequest) -> RemoteQuestionAnswerResult {
        service?.answerLocalQuestion(request, subscriptionID: id) ?? .rejected(reason: .notBound)
    }

    var onStop: (@MainActor () -> Void)? {
        get { service?.localStopHandler(subscriptionID: id) }
        set { service?.setLocalStopHandler(newValue, subscriptionID: id) }
    }

    func releaseLocalDraft(
        _ request: RemoteConversationLocalDraftReleaseRequest
    ) -> RemoteConversationLocalDraftReleaseResult {
        service?.releaseLocalDraftLocal(request, subscriptionID: id) ?? .rejected(reason: .notBound)
    }

    func cancel() {
        service?.cancelLocalSubscription(id)
    }
}

extension RemoteAccessService: SessionRemoteInputProbe {
    /// Input that Toastty typed for a phone or for an in-app sender. It is
    /// rare, so each write also drops panels that are gone. `byUserNow` is
    /// false when Toastty delivers a message that was queued earlier, and
    /// when an in-app sender that is not a person sends one.
    private func recordRemoteInput(panelID: UUID, byUserNow: Bool = true) {
        lastRemoteInputAtByPanelID = lastRemoteInputAtByPanelID.filter {
            store.state.workspaceSelection(containingPanelID: $0.key) != nil
        }
        lastRemoteUserInputAtByPanelID = lastRemoteUserInputAtByPanelID.filter {
            store.state.workspaceSelection(containingPanelID: $0.key) != nil
        }
        let now = Date()
        lastRemoteInputAtByPanelID[panelID] = now
        if byUserNow {
            lastRemoteUserInputAtByPanelID[panelID] = now
        }
    }

    func hasRemoteInput(panelID: UUID, since date: Date) -> Bool {
        if let deliveredAt = lastRemoteInputAtByPanelID[panelID], deliveredAt > date {
            return true
        }
        // A queued message waits for the next open prompt, and a delivered
        // one may still sit in the prompt until it is confirmed.
        return panelIDByConversationID.contains { conversationID, mappedPanelID in
            mappedPanelID == panelID
                && (sendQueue.entries(for: conversationID).isEmpty == false
                    || pendingSendCorrelator.conversationIDs.contains(conversationID))
        }
    }

    func lastRemoteUserInputAt(panelID: UUID) -> Date? {
        lastRemoteUserInputAtByPanelID[panelID]
    }

    /// A delivery whose Return was not confirmed. Rare, so each write also
    /// drops panels that are gone.
    private func recordUnconfirmedDelivery(panelID: UUID) {
        lastUnconfirmedDeliveryAtByPanelID = lastUnconfirmedDeliveryAtByPanelID.filter {
            store.state.workspaceSelection(containingPanelID: $0.key) != nil
        }
        lastUnconfirmedDeliveryAtByPanelID[panelID] = Date()
    }

    func lastUnconfirmedRemoteDeliveryAt(panelID: UUID) -> Date? {
        lastUnconfirmedDeliveryAtByPanelID[panelID]
    }

    /// A message or steer that Toastty typed into the panel's prompt. Rare,
    /// so each write also drops panels that are gone.
    private func recordPromptDelivery(panelID: UUID, at date: Date) {
        lastPromptDeliveryAtByPanelID = lastPromptDeliveryAtByPanelID.filter {
            store.state.workspaceSelection(containingPanelID: $0.key) != nil
        }
        lastPromptDeliveryAtByPanelID[panelID] = date
    }

    func lastRemotePromptDeliveryAt(panelID: UUID) -> Date? {
        lastPromptDeliveryAtByPanelID[panelID]
    }
}
