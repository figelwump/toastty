import CoreFoundation
import Foundation
import RemoteProtocol

public enum GatewayCompatibilityError: Error, Equatable, Sendable {
    case missingCapability(RemoteGatewayCapability)
    case invalidJSON
    case invalidEnvelope(String)
    case unsupportedProtocolVersion(String)
    case unsupportedEventsOutcome(String)
    case unsupportedSendStatus(String)
    case unsupportedSendRejectionReason(String)
    case unsupportedAPIErrorCode(String)
}

public struct GatewayCompatibilityDecoder: Sendable {
    public init() {}

    public func decodeHello(_ data: Data) throws -> RemoteGatewayHelloResponse {
        let object = try JSONObject(data)
        let protocolVersion = try object.requiredString("protocolVersion")
        try validateProtocolVersion(protocolVersion)
        return RemoteGatewayHelloResponse(
            protocolVersion: protocolVersion,
            minimumSupportedProtocolVersion: try object.requiredString(
                "minimumSupportedProtocolVersion"
            ),
            // Capabilities are additive hints. Keep the shared host model
            // strict, but let an older native client ignore capabilities it
            // does not understand instead of rejecting the entire handshake.
            capabilities: try object.requiredStringArray("capabilities")
                .compactMap(RemoteGatewayCapability.init(rawValue:))
        )
    }

    public func decodePairResponse(_ data: Data) throws -> RemoteGatewayPairResponse {
        let object = try JSONObject(data)
        try validateProtocolVersion(try object.requiredString("protocolVersion"))
        return try decode(RemoteGatewayPairResponse.self, from: object)
    }

    public func decodeSessionListResponse(_ data: Data) throws -> CompatibleSessionListSnapshot {
        let object = try JSONObject(data)
        try validateProtocolVersion(try object.requiredString("protocolVersion"))
        return try decodeSessionListSnapshot(try object.requiredObject("snapshot"))
    }

    public func decodeEventsResponse(_ data: Data) throws -> CompatibleGatewayEventsResponse {
        let object = try JSONObject(data)
        try validateProtocolVersion(try object.requiredString("protocolVersion"))
        switch try object.requiredString("outcome") {
        case "page":
            return .page(try decodeEventPage(try object.requiredObject("page")))
        case "resnapshot_required":
            return .resnapshotRequired
        case "not_found":
            return .conversationNotFound
        case let outcome:
            throw GatewayCompatibilityError.unsupportedEventsOutcome(outcome)
        }
    }

    public func decodeStreamMessage(_ data: Data) throws -> CompatibleGatewayStreamMessage {
        let object = try JSONObject(data)
        try validateProtocolVersion(try object.requiredString("protocolVersion"))
        switch try object.requiredString("type") {
        case "session_list":
            return .sessionList(try decodeSessionListSnapshot(try object.requiredObject("snapshot")))
        case "conversation_events":
            return .conversationEvents(try decodeEventPage(try object.requiredObject("page")))
        case "resnapshot_required":
            return .resnapshotRequired(
                conversationID: try decodeConversationID(object.requiredString("conversationID"))
            )
        case "conversation_live_text":
            // Live text is presentation: a body that this client cannot
            // read shows no live text and must not end the connection.
            guard let body = object.lossyObject("liveText"),
                  let liveText = try? decode(RemoteConversationLiveText.self, from: body) else {
                return .ignoredUnknown(type: "conversation_live_text")
            }
            return .conversationLiveText(liveText)
        case let type:
            return .ignoredUnknown(type: type)
        }
    }

    public func decodeEventPage(_ data: Data) throws -> CompatibleConversationEventPage {
        try decodeEventPage(JSONObject(data))
    }

    public func decodeSendResult(_ data: Data) throws -> RemoteMessageSendResult {
        let object = try JSONObject(data)
        switch try object.requiredString("status") {
        case "accepted", "uncertain", "duplicate", "queued":
            return try decode(RemoteMessageSendResult.self, from: object)
        case "rejected":
            let reason = try object.requiredString("reason")
            guard RemoteMessageRejectionReason(rawValue: reason) != nil else {
                throw GatewayCompatibilityError.unsupportedSendRejectionReason(reason)
            }
            return try decode(RemoteMessageSendResult.self, from: object)
        case let status:
            throw GatewayCompatibilityError.unsupportedSendStatus(status)
        }
    }

    private func decodeSessionListSnapshot(_ object: JSONObject) throws -> CompatibleSessionListSnapshot {
        CompatibleSessionListSnapshot(
            projectionRunID: try decodeProjectionRunID(object.requiredString("projectionRunID")),
            conversations: try object.requiredArray("conversations").map(decodeSummary),
            workspaces: ((try? object.requiredArray("workspaces")) ?? []).compactMap {
                try? decodeWorkspaceSummary($0)
            },
            generatedAt: try object.requiredDate("generatedAt"),
            // Tasks are presentation, so a malformed board shows no tasks
            // rather than failing the snapshot.
            tasks: object.lossyObject("tasks").map(decodeTaskBoard)
        )
    }

    /// Reads the task board leniently: a task this client cannot read, such
    /// as one in a group added later, is left out with its entries, and an
    /// unknown mark or pull request state reads as none.
    private func decodeTaskBoard(_ object: JSONObject) -> RemoteTaskBoard {
        let tasks = ((try? object.requiredArray("tasks")) ?? []).compactMap(decodeTaskSummary)
        let known = Set(tasks.map(\.id))
        func entries(_ key: String) -> [RemoteTaskBoardEntry] {
            ((try? object.requiredArray(key)) ?? []).compactMap { entry in
                guard let taskID = (try? entry.optionalUUID("taskID")) ?? nil, known.contains(taskID) else { return nil }
                return RemoteTaskBoardEntry(
                    taskID: taskID,
                    isLinkedChild: ((try? entry.optionalBool("isLinkedChild")) ?? nil) ?? false,
                    isContext: ((try? entry.optionalBool("isContext")) ?? nil) ?? false
                )
            }
        }
        return RemoteTaskBoard(
            tasks: tasks,
            needsYou: entries("needsYou"),
            running: entries("running"),
            idle: entries("idle"),
            toShip: ((try? object.requiredArray("toShip")) ?? []).compactMap { lane in
                guard let id = lane.lossyString("id"), let count = try? lane.requiredInt("count") else { return nil }
                func taskIDs(_ key: String) -> [UUID]? {
                    (try? lane.requiredStringArray(key)).map { $0.compactMap(UUID.init(uuidString:)).filter(known.contains) }
                }
                // Older Macs send only the recent tasks.
                return RemoteTaskShipLane(
                    id: id,
                    projectTitle: lane.lossyString("projectTitle") ?? "Other",
                    count: count,
                    recentTaskIDs: taskIDs("recentTaskIDs") ?? [],
                    taskIDs: taskIDs("taskIDs")
                )
            },
            doneCount: (try? object.requiredInt("doneCount")) ?? 0,
            finishedByProject: ((try? object.requiredArray("finishedByProject")) ?? []).compactMap { tally in
                guard let projectID = (try? tally.optionalUUID("projectWorkspaceID")) ?? nil else { return nil }
                return RemoteTaskProjectTally(
                    projectWorkspaceID: projectID,
                    toShipCount: (try? tally.requiredInt("toShipCount")) ?? 0,
                    doneCount: (try? tally.requiredInt("doneCount")) ?? 0
                )
            },
            // Absent from older Macs, which share no finished tasks.
            finishedTasksRevision: object.lossyString("finishedTasksRevision")
        )
    }

    private func decodeTaskSummary(_ object: JSONObject) -> RemoteTaskSummary? {
        guard let id = (try? object.optionalUUID("id")) ?? nil,
              let title = object.lossyString("title"),
              let group = object.lossyString("group").flatMap(RemoteTaskGroup.init(rawValue:)),
              let statusLine = object.lossyString("statusLine") else { return nil }
        let pullRequest = object.lossyObject("pullRequest").flatMap { pullRequest -> RemoteTaskPullRequest? in
            guard let number = try? pullRequest.requiredInt("number"),
                  let url = pullRequest.lossyString("url").flatMap(URL.init(string:)) else { return nil }
            return RemoteTaskPullRequest(
                number: number,
                url: url,
                state: pullRequest.lossyString("state").flatMap(RemoteTaskPullRequestState.init(rawValue:)),
                checks: pullRequest.lossyString("checks").flatMap(RemoteTaskPullRequestChecks.init(rawValue:))
            )
        }
        let parentTaskID = (try? object.optionalUUID("parentTaskID")) ?? nil
        return RemoteTaskSummary(
            id: id,
            hasRecord: ((try? object.optionalBool("hasRecord")) ?? nil) ?? true,
            title: title,
            group: group,
            mark: object.lossyString("mark").flatMap(RemoteTaskMark.init(rawValue:)),
            showsAgentActivity: (try? object.optionalBool("showsAgentActivity")) ?? false,
            statusLine: statusLine,
            rowSummary: object.lossyString("rowSummary"),
            stageTitle: object.lossyString("stageTitle") ?? "",
            stageReason: object.lossyString("stageReason") ?? "",
            projectWorkspaceID: (try? object.optionalUUID("projectWorkspaceID")) ?? nil,
            projectTitle: object.lossyString("projectTitle"),
            taskSpaceWorkspaceID: (try? object.optionalUUID("taskSpaceWorkspaceID")) ?? nil,
            pullRequest: pullRequest,
            activityAt: (try? object.requiredDate("activityAt")) ?? .distantPast,
            mergeControl: object.lossyObject("mergeControl").flatMap(decodeTaskMergeControl),
            actions: ((try? object.requiredArray("actions")) ?? []).compactMap(decodeTaskActionItem),
            // Absent without a request, and from older Macs.
            releaseAfterMergeRequestedAt: try? object.requiredDate("releaseAfterMergeRequestedAt"),
            // Older Macs send no parent and no child progress. A malformed
            // value reads as none and keeps the task.
            parentTaskID: parentTaskID,
            parentTaskTitle: parentTaskID == nil ? nil : object.lossyString("parentTaskTitle"),
            childProgress: object.lossyObject("childProgress").flatMap(decodeTaskChildProgress),
            // Absent from older Macs.
            macStep: object.lossyString("macStep"),
            // Absent from older Macs and while the task is not critical. A
            // malformed value reads as not critical and keeps the task.
            critical: object.lossyObject("critical").flatMap(decodeTaskCritical),
            // Absent from older Macs. An unknown reason reads as none.
            attention: object.lossyString("attention").flatMap(RemoteTaskAttention.init(rawValue:)),
            // Absent from older Macs, on tasks that are not releases, and
            // before a release reports. A release without its tags reads
            // as none.
            release: object.lossyObject("release")
                .flatMap { try? $0.requiredStringArray("tags") }
                .map(RemoteTaskRelease.init(tags:)),
            // Absent from older Macs. A malformed question or answer reads
            // as none and keeps the task: its question cards draw closed.
            question: object.lossyObject("question").flatMap { try? decode(RemoteTaskQuestion.self, from: $0) },
            questionAnswers: ((try? object.requiredArray("questionAnswers")) ?? []).compactMap {
                try? decode(RemoteTaskQuestionAnswer.self, from: $0)
            },
            // Absent from older Macs. A malformed Scratchpad is left out.
            scratchpads: ((try? object.requiredArray("scratchpads")) ?? []).compactMap {
                try? decode(RemoteTaskScratchpad.self, from: $0)
            }
        )
    }

    private func decodeTaskCritical(_ object: JSONObject) -> TaskCritical? {
        guard let reason = object.lossyString("reason"), let service = object.lossyString("service"),
              let since = try? object.requiredDate("since") else { return nil }
        return TaskCritical(reason: TaskCritical.Reason(rawValue: reason), service: service, since: since)
    }

    private func decodeTaskChildProgress(_ object: JSONObject) -> RemoteTaskChildProgress? {
        guard let merged = try? object.requiredInt("merged"), let total = try? object.requiredInt("total"),
              total > 0, (0...total).contains(merged) else { return nil }
        return RemoteTaskChildProgress(merged: merged, total: total)
    }

    /// A control of a kind this client does not know reads as none, so the
    /// task bar shows no control rather than a wrong one.
    private func decodeTaskMergeControl(_ object: JSONObject) -> RemoteTaskMergeControl? {
        guard let kind = object.lossyString("kind").flatMap(RemoteTaskMergeControlKind.init(rawValue:)),
              let title = object.lossyString("title") else { return nil }
        return RemoteTaskMergeControl(
            kind: kind,
            title: title,
            detail: object.lossyString("detail"),
            action: object.lossyObject("action").flatMap(decodeTaskActionItem),
            menu: ((try? object.requiredArray("menu")) ?? []).compactMap(decodeTaskActionItem),
            isMergeStarting: (try? object.optionalBool("isMergeStarting")) ?? nil
        )
    }

    /// An action this client does not know is left out of its list.
    private func decodeTaskActionItem(_ object: JSONObject) -> RemoteTaskActionItem? {
        guard let action = object.lossyString("action").flatMap(RemoteTaskAction.init(rawValue:)),
              let title = object.lossyString("title") else { return nil }
        return RemoteTaskActionItem(action: action, title: title)
    }

    private func decodeWorkspaceSummary(_ object: JSONObject) throws -> RemoteWorkspaceSummary {
        guard let id = try object.optionalUUID("id") else {
            throw GatewayCompatibilityError.invalidEnvelope("Missing workspace id")
        }
        return RemoteWorkspaceSummary(id: id, title: (try? object.optionalString("title")) ?? "Workspace",
            panels: ((try? object.requiredArray("panels")) ?? []).compactMap {
                try? decode(RemoteWorkspacePanel.self, from: $0)
            },
            annotations: ((try? object.requiredArray("annotations")) ?? []).compactMap(decodeWorkspaceAnnotation),
            // Nesting is presentation, so a malformed link leaves the
            // workspace top level rather than failing the snapshot.
            parentWorkspaceID: (try? object.optionalUUID("parentWorkspaceID")) ?? nil,
            spawningConversationID: ((try? object.optionalUUID("spawningConversationID")) ?? nil)
                .map(RemoteConversationID.init(rawValue:)),
            primaryAnnotationKey: object.lossyString("primaryAnnotationKey"),
            // Only the mark's presence is shown, so a time this client
            // cannot read still counts as done.
            doneAt: (try? object.requiredDate("doneAt"))
                ?? object.lossyString("doneAt").map { _ in Date.distantPast },
            // Absent from older hosts, whose subspaces all take the mark.
            acceptsDoneMark: ((try? object.optionalBool("acceptsDoneMark")) ?? nil) ?? true,
            // Absent from older hosts, which list the coordinator's
            // workspace as an ordinary one.
            isCoordinator: ((try? object.optionalBool("isCoordinator")) ?? nil) ?? false,
            coordinatorConversationID: ((try? object.optionalUUID("coordinatorConversationID")) ?? nil)
                .map(RemoteConversationID.init(rawValue:)),
            // Absent from an older Mac, whose coordinator chat then shows no
            // New line. One this client cannot read is left out too.
            coordinatorChatRead: object.lossyObject("coordinatorChatRead").flatMap { read in
                (try? read.requiredDate("timestamp")).map {
                    RemoteCoordinatorChatReadPoint(eventID: read.lossyString("eventID"), timestamp: $0)
                }
            },
            // Absent from an older Mac, whose quiet wake turns then show
            // open, as before.
            coordinatorQuietDigestsRevision: object.lossyString("coordinatorQuietDigestsRevision"),
            // Absent from an older Mac, whose coordinator chat then lists
            // only the conversation's own waiting messages, as before.
            coordinatorQueueRevision: object.lossyString("coordinatorQueueRevision"),
            // Absent from an older Mac, whose coordinator chat then lists
            // only the cards of the loaded messages, as before.
            coordinatorCardMessagesRevision: object.lossyString("coordinatorCardMessagesRevision"))
    }

    /// Annotations are display-only, so a malformed chip is dropped rather
    /// than failing its workspace, and an unreadable color falls back to the
    /// neutral chip.
    private func decodeWorkspaceAnnotation(_ object: JSONObject) -> RemoteWorkspaceAnnotation? {
        guard let key = object.lossyString("key"), let text = object.lossyString("text") else { return nil }
        let baseHex = object.lossyString("color").flatMap(WorkspaceAnnotationChipPalette.baseHex(fromColor:))
            ?? WorkspaceAnnotationChipPalette.fallbackBaseHex
        return RemoteWorkspaceAnnotation(
            key: key,
            text: text,
            url: object.lossyString("url").flatMap(URL.init(string:)),
            color: WorkspaceAnnotationChipPalette.hexString(baseHex)
        )
    }

    private func decodeSummary(_ object: JSONObject) throws -> CompatibleConversationSummary {
        let providerValue = try object.requiredString("provider")
        guard let provider = AgentKind(rawValue: providerValue) else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid provider")
        }
        let placementObject = try object.requiredObject("placement")
        let placement = RemoteConversationPlacement(
            workspaceID: try placementObject.optionalUUID("workspaceID"),
            workspaceTitle: try placementObject.optionalString("workspaceTitle"),
            panelID: try placementObject.optionalUUID("panelID"),
            workspaceTabID: placementObject.lossyString("workspaceTabID").flatMap(UUID.init(uuidString:)),
            workspaceTabTitle: placementObject.lossyString("workspaceTabTitle")
        )
        let inputAvailability = try decodeInputAvailability(try object.requiredObject("inputAvailability"))
        let pendingInteractionPreview: RemotePendingInteractionPreview?
        if case .pendingInteraction = inputAvailability,
           let previewObject = object.lossyObject("pendingInteractionPreview") {
            pendingInteractionPreview = try? decode(RemotePendingInteractionPreview.self, from: previewObject)
        } else {
            pendingInteractionPreview = nil
        }
        return CompatibleConversationSummary(
            conversationID: try decodeConversationID(object.requiredString("conversationID")),
            provider: provider,
            title: try object.requiredString("title"),
            placement: placement,
            cwd: try object.optionalString("cwd"),
            statusDetail: object.lossyString("statusDetail"),
            executionProfile: object.lossyObject("executionProfile").map {
                RemoteSessionExecutionProfile(
                    modelIdentifier: $0.lossyString("modelIdentifier"),
                    reasoningEffort: $0.lossyString("reasoningEffort")
                )
            },
            state: decodeDisplayState(try object.requiredString("state")),
            presentationStatus: decodePresentationStatus(
                try object.optionalString("presentationStatus")
            ),
            inputAvailability: inputAvailability,
            pendingInteractionPreview: pendingInteractionPreview,
            isFlaggedForLater: (try? object.optionalBool("isFlaggedForLater")) == true,
            turnStartedAt: try? object.requiredDate("turnStartedAt"),
            lastTurnDuration: object.lossyDouble("lastTurnDuration"),
            // Additive like `inputControl`: a malformed value reads as "not
            // waiting" rather than failing the snapshot.
            waiting: object.lossyObject("waiting").flatMap {
                try? decode(SessionWaitingSummary.self, from: $0).boundedForWire
            },
            // Additive: an older host omits it, and a malformed value reads
            // as "no controls" rather than failing the whole snapshot.
            inputControl: object.lossyObject("inputControl").flatMap {
                try? decode(RemoteConversationInputControl.self, from: $0)
            },
            projectionGeneration: try object.requiredUInt64("projectionGeneration"),
            latestSequence: try object.requiredUInt64("latestSequence"),
            updatedAt: try object.requiredDate("updatedAt")
        )
    }

    private func decodeDisplayState(_ rawValue: String) -> MobileSessionDisplayState {
        RemoteSessionState(rawValue: rawValue).map(MobileSessionDisplayState.known)
            ?? .unsupported(rawValue: rawValue)
    }

    private func decodePresentationStatus(
        _ rawValue: String?
    ) -> CompatibleSessionPresentationStatus? {
        guard let rawValue else { return nil }
        return RemoteSessionPresentationStatus(rawValue: rawValue)
            .map(CompatibleSessionPresentationStatus.known)
            ?? .unsupported(rawValue: rawValue)
    }

    private func decodeInputAvailability(_ object: JSONObject) throws -> CompatibleInputAvailability {
        switch try object.requiredString("kind") {
        case "open_prompt":
            return .openPrompt(epoch: try decode(RemoteInputEpoch.self, from: object.requiredObject("epoch")))
        case "local_draft":
            return .localDraft(epoch: try decode(RemoteInputEpoch.self, from: object.requiredObject("epoch")))
        case "pending_interaction":
            let identifiers = try object.requiredStringArray("interactionIDs")
                .map(RemotePendingInteraction.ID.init(rawValue:))
            return .pendingInteraction(interactionIDs: identifiers)
        case "unavailable":
            let rawReason = try object.requiredString("reason")
            let reason = RemoteInputUnavailableReason(rawValue: rawReason)
                .map(CompatibleInputUnavailableReason.known)
                ?? .unsupported(rawValue: rawReason)
            return .unavailable(reason: reason)
        case let kind:
            return .unsupported(rawKind: kind)
        }
    }

    private func decodeEventPage(_ object: JSONObject) throws -> CompatibleConversationEventPage {
        let pageConversationID = try decodeConversationID(object.requiredString("conversationID"))
        let events = try object.requiredArray("events").map { eventObject in
            try decodeEvent(eventObject, pageConversationID: pageConversationID)
        }
        return CompatibleConversationEventPage(
            conversationID: pageConversationID,
            projectionRunID: try decodeProjectionRunID(object.requiredString("projectionRunID")),
            projectionGeneration: try object.requiredUInt64("projectionGeneration"),
            // Preserve wire order. Sorting here would conceal a malformed or
            // downgraded host response before the paging/runtime invariants
            // can reject it, potentially turning corruption into silent gaps.
            events: events,
            latestSequence: try object.requiredUInt64("latestSequence"),
            firstAvailableSequence: try object.optionalUInt64("firstAvailableSequence"),
            historyTruncated: try object.optionalBool("historyTruncated") ?? false
        )
    }

    private func decodeEvent(
        _ object: JSONObject,
        pageConversationID: RemoteConversationID
    ) throws -> CompatibleConversationEvent {
        let conversationID = try decodeConversationID(object.requiredString("conversationID"))
        guard conversationID == pageConversationID else {
            throw GatewayCompatibilityError.invalidEnvelope("Event conversation ID does not match page")
        }
        let sequence = try object.requiredUInt64("sequence")
        let kind = try object.requiredString("kind")
        guard ConversationEventKind(rawValue: kind) != nil else {
            return .unknown(conversationID: conversationID, sequence: sequence, kind: kind)
        }

        if kind == ConversationEventKind.statusChanged.rawValue {
            do {
                return .statusChanged(try decodeStatusChangedEvent(object))
            } catch {
                return .unknown(conversationID: conversationID, sequence: sequence, kind: kind)
            }
        }

        do {
            return .known(try decode(ConversationEvent.self, from: object))
        } catch {
            // Known envelope kinds may acquire a future nested discriminator.
            // Preserve ordering/cursor progress without rejecting the page.
            return .unknown(conversationID: conversationID, sequence: sequence, kind: kind)
        }
    }

    private func decodeStatusChangedEvent(_ object: JSONObject) throws -> CompatibleStatusChangedEvent {
        let providerValue = try object.requiredString("provider")
        guard let provider = AgentKind(rawValue: providerValue) else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid event provider")
        }
        let payload = try object.requiredObject("payload")
        return CompatibleStatusChangedEvent(
            conversationID: try decodeConversationID(object.requiredString("conversationID")),
            sequence: try object.requiredUInt64("sequence"),
            eventID: try object.requiredString("eventID"),
            schemaVersion: try object.requiredInt("schemaVersion"),
            timestamp: try object.requiredDate("timestamp"),
            provider: provider,
            providerIdentity: try object.optionalString("providerIdentity"),
            turnID: try object.optionalString("turnID"),
            state: decodeDisplayState(try payload.requiredString("state")),
            inputAvailability: try decodeInputAvailability(try payload.requiredObject("inputAvailability"))
        )
    }

    private func validateProtocolVersion(_ version: String) throws {
        guard version == RemoteGatewayProtocol.version else {
            throw GatewayCompatibilityError.unsupportedProtocolVersion(version)
        }
    }

    private func decodeConversationID(_ value: String) throws -> RemoteConversationID {
        guard let uuid = UUID(uuidString: value) else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid conversation ID")
        }
        return RemoteConversationID(rawValue: uuid)
    }

    private func decodeProjectionRunID(_ value: String) throws -> RemoteProjectionRunID {
        guard let uuid = UUID(uuidString: value) else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid projection run ID")
        }
        return RemoteProjectionRunID(rawValue: uuid)
    }

    private func decode<Value: Decodable>(_ type: Value.Type, from object: JSONObject) throws -> Value {
        do {
            return try Self.decoder.decode(type, from: object.data())
        } catch let error as GatewayCompatibilityError {
            throw error
        } catch {
            throw GatewayCompatibilityError.invalidEnvelope(String(describing: error))
        }
    }

    private static var decoder: JSONDecoder { ConversationEventCoding.makeDecoder() }
}

private struct JSONObject {
    private let storage: [String: Any]

    init(_ data: Data) throws {
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw GatewayCompatibilityError.invalidJSON
            }
            storage = object
        } catch let error as GatewayCompatibilityError {
            throw error
        } catch {
            throw GatewayCompatibilityError.invalidJSON
        }
    }

    init(_ storage: [String: Any]) {
        self.storage = storage
    }

    func data() throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: storage, options: [.sortedKeys])
        } catch {
            throw GatewayCompatibilityError.invalidJSON
        }
    }

    func requiredString(_ key: String) throws -> String {
        guard let value = storage[key] as? String else {
            throw GatewayCompatibilityError.invalidEnvelope("Missing string \(key)")
        }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let value = storage[key] else { return nil }
        guard !(value is NSNull), let string = value as? String else {
            if value is NSNull { return nil }
            throw GatewayCompatibilityError.invalidEnvelope("Invalid string \(key)")
        }
        return string
    }

    func requiredUInt64(_ key: String) throws -> UInt64 {
        let number = try requiredNumber(key)
        let rawValue = number.stringValue
        guard rawValue.isEmpty == false,
              rawValue.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains),
              let value = UInt64(rawValue) else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid integer \(key)")
        }
        return value
    }

    func requiredInt(_ key: String) throws -> Int {
        let number = try requiredNumber(key)
        guard let value = Int(number.stringValue) else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid integer \(key)")
        }
        return value
    }

    func optionalUInt64(_ key: String) throws -> UInt64? {
        guard let value = storage[key], !(value is NSNull) else { return nil }
        return try requiredUInt64(key)
    }

    func optionalBool(_ key: String) throws -> Bool? {
        guard let value = storage[key], !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid bool \(key)")
        }
        return number.boolValue
    }

    func optionalUUID(_ key: String) throws -> UUID? {
        guard let value = try optionalString(key) else { return nil }
        guard let uuid = UUID(uuidString: value) else {
            throw GatewayCompatibilityError.invalidEnvelope("Invalid UUID \(key)")
        }
        return uuid
    }

    func requiredObject(_ key: String) throws -> JSONObject {
        guard let object = storage[key] as? [String: Any] else {
            throw GatewayCompatibilityError.invalidEnvelope("Missing object \(key)")
        }
        return JSONObject(object)
    }

    /// Optional additive fields must not make a known snapshot unusable when a
    /// future host changes their nested representation.
    func lossyObject(_ key: String) -> JSONObject? {
        guard let object = storage[key] as? [String: Any] else { return nil }
        return JSONObject(object)
    }

    /// Optional additive display copy should never make the authoritative
    /// session facts unusable when an older or future host omits it or changes
    /// its representation.
    /// A JSON number as a double. Booleans bridge to `NSNumber` too, so they
    /// are turned away rather than read as 0 or 1.
    func lossyDouble(_ key: String) -> Double? {
        guard let number = storage[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return number.doubleValue
    }

    func lossyString(_ key: String) -> String? {
        storage[key] as? String
    }

    func requiredArray(_ key: String) throws -> [JSONObject] {
        guard let array = storage[key] as? [[String: Any]] else {
            throw GatewayCompatibilityError.invalidEnvelope("Missing object array \(key)")
        }
        return array.map(JSONObject.init)
    }

    func requiredStringArray(_ key: String) throws -> [String] {
        guard let array = storage[key] as? [String] else {
            throw GatewayCompatibilityError.invalidEnvelope("Missing string array \(key)")
        }
        return array
    }

    func requiredDate(_ key: String) throws -> Date {
        let value = try requiredString(key)
        let data = try JSONEncoder().encode(value)
        if let date = try? ConversationEventCoding.makeDecoder().decode(Date.self, from: data) { return date }
        throw GatewayCompatibilityError.invalidEnvelope("Invalid date \(key)")
    }

    private func requiredNumber(_ key: String) throws -> NSNumber {
        guard let number = storage[key] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw GatewayCompatibilityError.invalidEnvelope("Missing integer \(key)")
        }
        return number
    }
}
