import RemoteProtocol
import Foundation
import Testing
@testable import CoreState

struct ConversationEventCodingTests {
    static let conversationID = RemoteConversationID(rawValue: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!)
    static let bindingID = UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!
    static let timestamp = Date(timeIntervalSince1970: 1_786_000_805.25)

    static func makeEvent(_ payload: ConversationEventPayload, turnID: String? = nil) -> ConversationEvent {
        ConversationEvent(
            conversationID: conversationID,
            sequence: 7,
            eventID: "codex:test",
            timestamp: timestamp,
            provider: .codex,
            providerIdentity: "msg_test",
            turnID: turnID,
            payload: payload
        )
    }

    static let samplePayloads: [ConversationEventPayload] = [
        .userMessage(ConversationUserMessagePayload(text: "hello", origin: .remote, clientRequestID: "req-1")),
        .assistantMessage(ConversationAssistantMessagePayload(text: "hi", phase: .final)),
        .toolStarted(ConversationToolStartedPayload(callID: "call_1", toolName: "exec_command", detail: "ls")),
        .toolFinished(ConversationToolFinishedPayload(callID: "call_1", toolName: "exec_command", outcome: .succeeded, detail: "ok")),
        .statusChanged(ConversationStatusChangedPayload(
            state: .awaitingInput,
            inputAvailability: .openPrompt(epoch: RemoteInputEpoch(bindingID: bindingID, counter: 3))
        )),
        .interactionPresented(RemotePendingInteraction(
            id: RemotePendingInteraction.ID(rawValue: "codex:approval:appr_1"),
            kind: .permission,
            providerCallID: "call_1",
            providerApprovalID: "appr_1",
            prompt: "Approve rm -rf build",
            inputEpoch: RemoteInputEpoch(bindingID: bindingID, counter: 2),
            presentedAt: timestamp
        )),
        .interactionResolved(ConversationInteractionResolvedPayload(
            interactionID: RemotePendingInteraction.ID(rawValue: "codex:approval:appr_1"),
            resolution: .superseded
        )),
        .interactionResolved(ConversationInteractionResolvedPayload(
            interactionID: RemotePendingInteraction.ID(rawValue: "claude:call:toolu_1"),
            resolution: .resolved,
            answers: [RemoteInteractionAnswer(questionID: "decision", selectedOptionIDs: ["always:0"])],
            answeredBy: .device(id: UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!, name: "Work iPhone")
        )),
        .subagentSummary(ConversationSubagentSummaryPayload(
            subagentID: "thread-1",
            displayName: "audit_worker",
            phase: .started,
            detail: "/root/audit_worker"
        )),
        .sessionBindingChanged(ConversationSessionBindingChangedPayload(
            reason: .runtimeResumed,
            providerSessionID: "0190-session",
            providerSessionFilePath: "/tmp/rollout.jsonl"
        )),
        .sendDeliveryUnconfirmed(ConversationSendDeliveryUnconfirmedPayload(
            clientRequestID: "req-unconfirmed"
        )),
    ]

    @Test func everyEventKindRoundTripsThroughWireJSON() throws {
        let encoder = ConversationEventCoding.makeEncoder()
        let decoder = ConversationEventCoding.makeDecoder()
        for payload in Self.samplePayloads {
            let event = Self.makeEvent(payload, turnID: "turn-1")
            let data = try encoder.encode(event)
            let decoded = try decoder.decode(ConversationEvent.self, from: data)
            #expect(decoded == event)
        }
    }

    @Test func wireDiscriminatorsAreSnakeCase() throws {
        let encoder = ConversationEventCoding.makeEncoder()
        var kindStrings: Set<String> = []
        for payload in Self.samplePayloads {
            let data = try encoder.encode(Self.makeEvent(payload))
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            kindStrings.insert(try #require(object["kind"] as? String))
        }
        #expect(kindStrings == [
            "user_message",
            "assistant_message",
            "tool_started",
            "tool_finished",
            "status_changed",
            "interaction_presented",
            "interaction_resolved",
            "subagent_summary",
            "session_binding_changed",
            "send_delivery_unconfirmed",
        ])
    }

    @Test func aResolutionDecodesWithoutAnAnswererAndWithOneItDoesNotKnow() throws {
        let decoder = ConversationEventCoding.makeDecoder()
        func resolution(_ answeredBy: String?) throws -> ConversationInteractionResolvedPayload {
            let field = answeredBy.map { #","answeredBy":\#($0)"# } ?? ""
            let json = #"{"interactionID":"claude:call:toolu_1","resolution":"resolved","answers":[{"questionID":"decision","selectedOptionIDs":["deny"]}]\#(field)}"#
            return try decoder.decode(ConversationInteractionResolvedPayload.self, from: Data(json.utf8))
        }
        let deny = [RemoteInteractionAnswer(questionID: "decision", selectedOptionIDs: ["deny"])]

        // An older host: no field. The key is also left out when unknown.
        #expect(try resolution(nil).answeredBy == nil)
        let encoded = try ConversationEventCoding.makeEncoder().encode(try resolution(nil))
        #expect(String(decoding: encoded, as: UTF8.self).contains("answeredBy") == false)

        // The Mac, and a paired device.
        #expect(try resolution(#"{"kind":"mac"}"#).answeredBy == .mac)
        let deviceID = UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!
        let device = try #require(try resolution(
            #"{"kind":"device","deviceID":"CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC","deviceName":"Phone"}"#
        ).answeredBy)
        #expect(device == .device(id: deviceID, name: "Phone"))
        #expect(device.isDevice(deviceID))
        // A reader compares the ID as a UUID, whatever its letter case.
        #expect(RemoteInteractionAnswerer(kind: "device", deviceID: deviceID.uuidString.lowercased()).isDevice(deviceID))
        #expect(device.isDevice(UUID()) == false)
        #expect(RemoteInteractionAnswerer.mac.isDevice(deviceID) == false)

        // A newer host: a kind this reader does not know stays readable, and
        // a shape it cannot decode costs only the answerer, not the answers.
        #expect(try resolution(#"{"kind":"watch","extra":1}"#).answeredBy?.kind == "watch")
        for unknown in [#""mac""#, #"{"deviceID":7}"#, "[]", "null"] {
            let decoded = try resolution(unknown)
            #expect(decoded.answeredBy == nil)
            #expect(decoded.answers == deny)
            #expect(decoded.resolution == .resolved)
        }
    }

    @Test func anAnswerersDeviceNameIsCleanedAndBounded() throws {
        // As long as a paired device's name can be, so two devices' names
        // never read the same.
        let name = "Phone\u{202E}\n" + String(repeating: "x", count: 200)
        let answerer = RemoteInteractionAnswerer.device(id: UUID(), name: name)
        #expect(answerer.deviceName == "Phone " + String(repeating: "x", count: 74))
        #expect(answerer.deviceName?.count == RemoteGatewayProtocol.maximumDeviceNameLength)
        // A card draws the name inside its line. A line separator, which a
        // device's name can hold, must not start a line of the name's own.
        let forged = RemoteInteractionAnswerer.device(id: UUID(), name: "Work iPhone\u{2028}Denied · on the Mac")
        #expect(forged.deviceName == "Work iPhone Denied · on the Mac")
        // A name that came over the wire gets the same treatment.
        let json = #"{"kind":"device","deviceName":"A\u0007B"}"#
        let decoded = try JSONDecoder().decode(RemoteInteractionAnswerer.self, from: Data(json.utf8))
        #expect(decoded.deviceName == "AB")
    }

    @Test func timestampsEncodeAsFractionalISO8601() throws {
        let encoder = ConversationEventCoding.makeEncoder()
        let data = try encoder.encode(Self.makeEvent(Self.samplePayloads[0]))
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""timestamp":"2026-08-06T07:20:05.250Z""#))
    }

    @Test func availabilityCasesEncodeSnakeCaseKinds() throws {
        let encoder = ConversationEventCoding.makeEncoder()
        let decoder = ConversationEventCoding.makeDecoder()
        let epoch = RemoteInputEpoch(bindingID: Self.bindingID, counter: 4)
        let cases: [(RemoteInputAvailability, String)] = [
            (.unavailable(reason: .unknownProviderState), #""kind":"unavailable""#),
            (.unavailable(reason: .sessionWritesDisabled), #""reason":"session_writes_disabled""#),
            (.openPrompt(epoch: epoch), #""kind":"open_prompt""#),
            (.pendingInteraction(interactionIDs: [RemotePendingInteraction.ID(rawValue: "codex:call:c1")]), #""kind":"pending_interaction""#),
            (.localDraft(epoch: epoch), #""kind":"local_draft""#),
        ]
        for (availability, expectedFragment) in cases {
            let data = try encoder.encode(availability)
            let json = try #require(String(data: data, encoding: .utf8))
            #expect(json.contains(expectedFragment))
            let decoded = try decoder.decode(RemoteInputAvailability.self, from: data)
            #expect(decoded == availability)
        }
        let unavailableJSON = try #require(String(
            data: try encoder.encode(RemoteInputAvailability.unavailable(reason: .unknownProviderState)),
            encoding: .utf8
        ))
        #expect(unavailableJSON.contains(#""reason":"unknown_provider_state""#))
    }

    @Test func decoderAcceptsWholeSecondTimestamps() throws {
        let decoder = ConversationEventCoding.makeDecoder()
        let json = #"{"bindingID":"BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB","counter":1}"#
        let epoch = try decoder.decode(RemoteInputEpoch.self, from: Data(json.utf8))
        #expect(epoch.counter == 1)

        struct Dated: Codable, Equatable {
            var at: Date
        }
        let whole = try decoder.decode(Dated.self, from: Data(#"{"at":"2026-08-06T07:20:05Z"}"#.utf8))
        #expect(whole.at == Date(timeIntervalSince1970: 1_786_000_805))
    }

    @Test func conversationReadAcknowledgementModelsRoundTrip() throws {
        let encoder = ConversationEventCoding.makeEncoder()
        let decoder = ConversationEventCoding.makeDecoder()
        let request = RemoteConversationReadAcknowledgementRequest(
            conversationID: Self.conversationID,
            projectionRunID: RemoteProjectionRunID(
                rawValue: UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!
            ),
            projectionGeneration: 4,
            observedThroughSequence: 19
        )
        #expect(try decoder.decode(
            RemoteConversationReadAcknowledgementRequest.self,
            from: encoder.encode(request)
        ) == request)

        for result in [
            RemoteConversationReadAcknowledgementResult.acknowledged,
            .alreadyRead,
            .staleBoundary,
            .conversationNotFound,
        ] {
            let response = RemoteConversationReadAcknowledgementResponse(result: result)
            #expect(try decoder.decode(
                RemoteConversationReadAcknowledgementResponse.self,
                from: encoder.encode(response)
            ) == response)
        }
    }

    @Test func snapshotAndPageModelsRoundTrip() throws {
        let encoder = ConversationEventCoding.makeEncoder()
        let decoder = ConversationEventCoding.makeDecoder()

        let summary = RemoteConversationSummary(
            conversationID: Self.conversationID,
            provider: .codex,
            title: "Sync job work",
            placement: RemoteConversationPlacement(workspaceID: UUID(), panelID: UUID()),
            cwd: "/tmp/demo",
            state: .awaitingInput,
            presentationStatus: .needsApproval,
            statusDetail: "Approve the proposed command",
            inputAvailability: .openPrompt(epoch: RemoteInputEpoch(bindingID: Self.bindingID, counter: 1)),
            projectionGeneration: 2,
            latestSequence: 41,
            updatedAt: Self.timestamp
        )
        let encodedSummary = try encoder.encode(summary)
        let encodedSummaryJSON = try #require(String(data: encodedSummary, encoding: .utf8))
        #expect(encodedSummaryJSON.contains(#""presentationStatus":"needs_approval""#))
        #expect(encodedSummaryJSON.contains(#""statusDetail":"Approve the proposed command""#))
        #expect(try decoder.decode(RemoteConversationSummary.self, from: encodedSummary) == summary)

        var legacySummary = summary
        legacySummary.presentationStatus = nil
        legacySummary.statusDetail = nil
        let legacySummaryJSON = try #require(String(
            data: try encoder.encode(legacySummary),
            encoding: .utf8
        ))
        #expect(legacySummaryJSON.contains("presentationStatus") == false)
        #expect(legacySummaryJSON.contains("statusDetail") == false)
        #expect(try decoder.decode(
            RemoteConversationSummary.self,
            from: try encoder.encode(legacySummary)
        ).statusDetail == nil)

        let snapshot = RemoteSessionListSnapshot(
            projectionRunID: RemoteProjectionRunID(),
            conversations: [summary],
            generatedAt: Self.timestamp
        )
        let decodedSnapshot = try decoder.decode(
            RemoteSessionListSnapshot.self,
            from: try encoder.encode(snapshot)
        )
        #expect(decodedSnapshot == snapshot)

        let page = ConversationEventPage(
            conversationID: Self.conversationID,
            projectionRunID: snapshot.projectionRunID,
            projectionGeneration: 2,
            events: [Self.makeEvent(Self.samplePayloads[0])],
            latestSequence: 41
        )
        let decodedPage = try decoder.decode(
            ConversationEventPage.self,
            from: try encoder.encode(page)
        )
        #expect(decodedPage == page)
        #expect(decodedPage.continuationCursor?.afterSequence == 7)
        #expect(decodedPage.continuationCursor?.projectionGeneration == 2)
    }
}
