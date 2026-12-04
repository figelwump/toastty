import Foundation
import RemoteProtocol

/// Closed route catalog for the gateway. Unknown paths never inherit policy
/// from a neighboring endpoint, and known paths accept exactly one method.
enum RemoteGatewayRoute: CaseIterable, Hashable, Sendable {
    case preview
    case previewResource
    case hello
    case browserPair
    case nativePairingExchange
    case sessions
    case conversationEvents
    case conversationReadAcknowledge
    case workspaceDone
    case conversationFlag
    case conversationClose
    case conversationQueueUpdate
    case conversationInterrupt
    case conversationLocalDraftRelease
    case sessionStartOptions
    case sessionStart
    case sessionStartWithAttachments
    case taskCreateOptions
    case taskCreate
    case taskCreateWithAttachments
    case questionAnswer
    case messageSend
    case messageSendWithAttachments
    case subscribe
    case nativeDevice
    case nativeDeviceRevoke
    case nativePushConfiguration
    case nativePushRegistration
    case taskAction
    case taskArchiveCheck
    case coordinatorSend
    case coordinatorSendWithAttachments
    case coordinatorChatRead
    case coordinatorQuietDigests
    case coordinatorQueue
    case coordinatorAttachmentImage
    case finishedTasks
    case coordinatorCardMessages

    var path: String {
        switch self {
        case .preview: "/api/preview.get"
        case .previewResource: "/api/preview.resource.get"
        case .hello: "/api/hello"
        case .browserPair: "/api/pair"
        case .nativePairingExchange: "/v1/native-pairing/exchange"
        case .sessions: "/api/sessions"
        case .conversationEvents: "/api/conversation.events.get"
        case .conversationReadAcknowledge: "/api/conversation.read.acknowledge"
        case .workspaceDone: "/api/workspace.done.set"
        case .conversationFlag: "/api/conversation.flag.set"
        case .conversationClose: "/api/conversation.close"
        case .conversationQueueUpdate: "/api/conversation.queue.update"
        case .conversationInterrupt: "/api/conversation.interrupt"
        case .conversationLocalDraftRelease: "/api/conversation.draft.release"
        case .sessionStartOptions: RemoteSessionStartPolicy.optionsPath
        case .sessionStart: RemoteSessionStartPolicy.startPath
        case .sessionStartWithAttachments: RemoteSessionStartPolicy.startWithAttachmentsPath
        case .taskCreateOptions: RemoteTaskCreatePolicy.optionsPath
        case .taskCreate: RemoteTaskCreatePolicy.createPath
        case .taskCreateWithAttachments: RemoteTaskCreatePolicy.createWithAttachmentsPath
        case .questionAnswer: "/api/conversation.question.answer"
        case .messageSendWithAttachments: RemoteAttachmentPolicy.sendPath
        case .messageSend: "/api/conversation.message.send"
        case .subscribe: "/api/subscribe"
        case .nativeDevice: "/v1/native-device"
        case .nativeDeviceRevoke: "/v1/native-device/revoke"
        case .nativePushConfiguration: RemotePushPolicy.configurationPath
        case .nativePushRegistration: RemotePushPolicy.registrationPath
        case .taskAction: RemoteTaskActionPolicy.actionPath
        case .taskArchiveCheck: RemoteTaskActionPolicy.archiveCheckPath
        case .coordinatorSend: RemoteCoordinatorSendPolicy.sendPath
        case .coordinatorSendWithAttachments: RemoteCoordinatorSendPolicy.sendWithAttachmentsPath
        case .coordinatorChatRead: RemoteCoordinatorChatReadPolicy.readPath
        case .coordinatorQuietDigests: RemoteCoordinatorQuietDigestsPolicy.path
        case .coordinatorQueue: RemoteCoordinatorQueuePolicy.path
        case .coordinatorAttachmentImage: RemoteCoordinatorAttachmentImagePolicy.path
        case .finishedTasks: RemoteFinishedTasksPolicy.path
        case .coordinatorCardMessages: RemoteCoordinatorCardMessagesPolicy.path
        }
    }
}

struct RemoteGatewayRoutePolicy: Equatable, Sendable {
    enum Origin: Equatable, Sendable {
        /// A presented Origin must be allowlisted, but it may be absent.
        case optionalAllowed
        /// Browser-cookie traffic must present an allowlisted Origin. Native
        /// Bearer traffic may omit it, but a presented value is still checked.
        case browserCredentialRequired
        /// An allowlisted Origin must be present.
        case requiredAllowed
        /// Any Origin or browser fetch metadata makes this route ineligible.
        case browserContextForbidden
    }

    enum Authentication: Equatable, Sendable {
        case none
        case browserPairing
        case browserOrNative
        case nativeBearer
    }

    enum Scope: Equatable, Sendable {
        case none
        case read
        case send
    }

    var route: RemoteGatewayRoute
    var method: String
    var origin: Origin
    var authentication: Authentication
    var scope: Scope

    static let fixed: [RemoteGatewayRoute: RemoteGatewayRoutePolicy] = [
        .preview: .init(route: .preview, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        .previewResource: .init(route: .previewResource, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        .hello: .init(route: .hello, method: "GET", origin: .optionalAllowed, authentication: .none, scope: .none),
        .browserPair: .init(route: .browserPair, method: "POST", origin: .requiredAllowed, authentication: .browserPairing, scope: .none),
        .nativePairingExchange: .init(route: .nativePairingExchange, method: "POST", origin: .browserContextForbidden, authentication: .none, scope: .none),
        .sessions: .init(route: .sessions, method: "GET", origin: .optionalAllowed, authentication: .browserOrNative, scope: .read),
        .conversationEvents: .init(route: .conversationEvents, method: "POST", origin: .browserCredentialRequired, authentication: .browserOrNative, scope: .read),
        .conversationReadAcknowledge: .init(route: .conversationReadAcknowledge, method: "POST", origin: .browserCredentialRequired, authentication: .browserOrNative, scope: .read),
        // Changing workspace state is a write, so it needs the send scope
        // even though it sends no text to an agent.
        .workspaceDone: .init(route: .workspaceDone, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .conversationFlag: .init(route: .conversationFlag, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .conversationClose: .init(route: .conversationClose, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        // Editing the Mac-side queue, stopping a turn, and releasing a Mac
        // draft change what the agent receives, so each needs send scope
        // like a message send.
        .conversationQueueUpdate: .init(route: .conversationQueueUpdate, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .conversationInterrupt: .init(route: .conversationInterrupt, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .conversationLocalDraftRelease: .init(route: .conversationLocalDraftRelease, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        // The options answer says whether this device may start, so reading
        // it needs only read. Starting sends a first message, so it needs
        // send; the handler checks the separate start permission itself.
        .sessionStartOptions: .init(route: .sessionStartOptions, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        .sessionStart: .init(route: .sessionStart, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .sessionStartWithAttachments: .init(route: .sessionStartWithAttachments, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        // A task starts an agent with the task as its first message, so the
        // create routes follow the session start routes.
        .taskCreateOptions: .init(route: .taskCreateOptions, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        .taskCreate: .init(route: .taskCreate, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .taskCreateWithAttachments: .init(route: .taskCreateWithAttachments, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .questionAnswer: .init(route: .questionAnswer, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .messageSendWithAttachments: .init(route: .messageSendWithAttachments, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .messageSend: .init(route: .messageSend, method: "POST", origin: .browserCredentialRequired, authentication: .browserOrNative, scope: .send),
        .subscribe: .init(route: .subscribe, method: "GET", origin: .browserCredentialRequired, authentication: .browserOrNative, scope: .read),
        .nativeDevice: .init(route: .nativeDevice, method: "GET", origin: .optionalAllowed, authentication: .nativeBearer, scope: .none),
        .nativeDeviceRevoke: .init(route: .nativeDeviceRevoke, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .none),
        .nativePushConfiguration: .init(route: .nativePushConfiguration, method: "GET", origin: .optionalAllowed, authentication: .nativeBearer, scope: .none),
        .nativePushRegistration: .init(route: .nativePushRegistration, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .none),
        // Task actions change tasks on the Mac, so they need send scope; the
        // handler also checks the device's Task actions switch. The archive
        // check reads git state only to offer an archive, so it needs the
        // same.
        .taskAction: .init(route: .taskAction, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .taskArchiveCheck: .init(route: .taskArchiveCheck, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        // A message to the coordinator is a send, and the coordinator makes
        // a task from it, so these follow the task create routes; the
        // handler checks the start permission itself.
        .coordinatorSend: .init(route: .coordinatorSend, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        .coordinatorSendWithAttachments: .init(route: .coordinatorSendWithAttachments, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .send),
        // A read of the coordinator's chat changes only what the chat marks
        // as new, as a read acknowledgement does, so it needs the read scope
        // that showing the chat needs.
        .coordinatorChatRead: .init(route: .coordinatorChatRead, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        // Which wake turns are quiet changes only how the coordinator's chat
        // folds, so it needs the read scope that showing the chat needs.
        .coordinatorQuietDigests: .init(route: .coordinatorQuietDigests, method: "GET", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        // The coordinator's waiting messages are what the coordinator's
        // chat shows below its rows, so reading them needs the read scope
        // that showing the chat needs. Their text is not sent yet, so only a
        // native device reads it, never a browser. Changing them goes
        // through `conversationQueueUpdate`, which needs send.
        .coordinatorQueue: .init(route: .coordinatorQueue, method: "GET", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        // An image attached to a message in the coordinator's chat is part
        // of what the chat shows, so it needs the read scope that showing
        // the chat needs, as a preview does.
        .coordinatorAttachmentImage: .init(route: .coordinatorAttachmentImage, method: "POST", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        // The titles of finished tasks are what a chat's chips show, as the
        // task board's titles are, so reading them needs the read scope
        // that the board needs. Only the native app draws chips from them.
        .finishedTasks: .init(route: .finishedTasks, method: "GET", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
        // The coordinator's messages with cards are part of its chat, so
        // reading them needs the read scope that showing the chat needs.
        // Only the native app draws cards from them.
        .coordinatorCardMessages: .init(route: .coordinatorCardMessages, method: "GET", origin: .optionalAllowed, authentication: .nativeBearer, scope: .read),
    ]

    static func policy(for path: String) -> RemoteGatewayRoutePolicy? {
        guard let route = RemoteGatewayRoute.allCases.first(where: { $0.path == path }) else {
            return nil
        }
        return fixed[route]
    }
}
