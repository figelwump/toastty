@testable import CoreState
import Foundation
import RemoteProtocol
import Testing

/// The gateway side of the coordinator's messages with cards, which a device
/// reads for the rows of cards that wait: the wire contract, old and new on
/// both sides, and the device checks. Which messages the Mac shares is in
/// `CoordinatorWaitingCardsTests`.
struct RemoteCoordinatorCardMessagesGatewayTests {
    private typealias Support = RemoteGatewayRequestHandlerTests

    private static let identity = "owner@example.com"
    private static let conversationID = RemoteConversationID()
    private static let runID = RemoteProjectionRunID()

    private static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        try ConversationEventCoding.makeEncoder().encode(value)
    }

    private static func messages(
        _ sequences: [UInt64], conversationID: RemoteConversationID = conversationID,
        runID: RemoteProjectionRunID = runID, generation: UInt64 = 1
    ) -> RemoteCoordinatorCardMessages {
        RemoteCoordinatorCardMessages(
            conversationID: conversationID, projectionRunID: runID, projectionGeneration: generation,
            events: sequences.map { sequence in
                ConversationEvent(
                    conversationID: conversationID, sequence: sequence, eventID: "event-\(sequence)",
                    timestamp: Date(timeIntervalSince1970: 1_786_200_000 + Double(sequence)), provider: .claude,
                    payload: .assistantMessage(ConversationAssistantMessagePayload(text: "Message \(sequence)", phase: .final))
                )
            }
        )
    }

    // MARK: - Codec

    @Test func theRevisionNamesTheMessagesOfOneProjection() throws {
        let list = Self.messages([3, 8])
        let decoder = ConversationEventCoding.makeDecoder()
        #expect(try decoder.decode(RemoteCoordinatorCardMessages.self, from: Self.encode(list)) == list)
        #expect(list.messages.map(\.text) == ["Message 3", "Message 8"])
        #expect(list.revision == Self.messages([3, 8]).revision)
        #expect(list.revision.count == 16)
        // Another message, a conversation that started again, and a Mac that
        // relaunched: the sequences name other events, so the device reads
        // the list again.
        for other in [
            Self.messages([]), Self.messages([3]), Self.messages([3, 8, 9]), Self.messages([3, 8], generation: 2),
            Self.messages([3, 8], runID: RemoteProjectionRunID()), Self.messages([3, 8], conversationID: RemoteConversationID()),
        ] {
            #expect(other.revision != list.revision)
        }
        // The answer stays small: the newest messages.
        let many = Self.messages((1 ... 260).map(UInt64.init))
        #expect(many.messages.count == RemoteCoordinatorCardMessagesPolicy.limit)
        #expect(many.messages.last?.sequence == 260)
    }

    /// The coordinator's workspace carries the revision. An older Mac omits
    /// it, and one that a device cannot read is left out.
    @Test func theWorkspaceCarriesTheRevisionSafely() throws {
        let decoder = ConversationEventCoding.makeDecoder()
        let workspace = RemoteWorkspaceSummary(
            id: UUID(), title: "Coordinator", panels: [], isCoordinator: true,
            coordinatorCardMessagesRevision: Self.messages([3]).revision
        )
        #expect(try decoder.decode(RemoteWorkspaceSummary.self, from: Self.encode(workspace)) == workspace)
        let older = RemoteWorkspaceSummary(id: UUID(), title: "Coordinator", panels: [], isCoordinator: true)
        #expect(String(decoding: try Self.encode(older), as: UTF8.self).contains("CardMessages") == false)
        #expect(try decoder.decode(RemoteWorkspaceSummary.self, from: Self.encode(older)).coordinatorCardMessagesRevision == nil)
        var object = try #require(try JSONSerialization.jsonObject(with: Self.encode(workspace)) as? [String: Any])
        object["coordinatorCardMessagesRevision"] = 7
        let malformed = try decoder.decode(RemoteWorkspaceSummary.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(malformed.coordinatorCardMessagesRevision == nil)
        #expect(malformed.isCoordinator)
    }

    // MARK: - Read

    @Test func aPairedDeviceReadsTheMessagesWithReadAccessAlone() throws {
        let (handler, store, _) = Support.makeHandler()
        let native = try Support.nativeCredential(handler: handler, store: store, identity: Self.identity)
        let headers = [("authorization", "Bearer \(native.credential)"), ("tailscale-user-login", Self.identity)]
        func respond(
            _ method: String = "GET", headers override: [(String, String)]? = nil
        ) throws -> RemoteGatewayHTTPResponse {
            guard case .respond(let response) = handler.handle(
                Support.request(
                    method, RemoteCoordinatorCardMessagesPolicy.path, headerFields: override ?? headers, body: Data()
                ),
                at: Support.now
            ) else { throw CocoaError(.coderInvalidValue) }
            return response
        }

        // Nothing to share, as while the Mac reads the transcript: no empty
        // list, so a device keeps the one that it has.
        #expect(try respond().status == 404)
        handler.coordinatorCardMessagesHandler = { nil }
        #expect(try respond().status == 404)

        let list = Self.messages([3, 8])
        var reads = 0
        handler.coordinatorCardMessagesHandler = {
            reads += 1
            return list
        }
        #expect(try store.setScopes([.read], forDevice: native.device.id) == true)
        let read = try respond()
        #expect(read.status == 200)
        #expect(try ConversationEventCoding.makeDecoder().decode(RemoteCoordinatorCardMessages.self, from: read.body) == list)
        #expect(reads == 1)

        // Only a paired device, and only a GET.
        #expect(try respond(headers: [("tailscale-user-login", Self.identity)]).status == 401)
        #expect(try respond(headers: [("authorization", "Bearer unknown"), ("tailscale-user-login", Self.identity)]).status == 401)
        #expect(try respond("POST").status != 200)
        #expect(reads == 1)
    }
}
