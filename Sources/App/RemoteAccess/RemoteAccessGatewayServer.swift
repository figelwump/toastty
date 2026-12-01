import RemoteProtocol
import CoreState
import Foundation
import Network

struct RemoteAccessWebSocketCounts: Equatable, Sendable {
    var total: Int
    var native: Int
}

/// Safe, actionable categories; never expose raw system error descriptions.
enum RemoteAccessListenerFailure: Error, Equatable, Sendable {
    case portInUse
    case permissionDenied
    case unavailable

    init(_ error: any Error) {
        let code: POSIXErrorCode?
        if let error = error as? NWError, case .posix(let value) = error {
            code = value
        } else {
            code = (error as? POSIXError)?.code
        }
        switch code {
        case .EADDRINUSE: self = .portInUse
        case .EACCES, .EPERM: self = .permissionDenied
        default: self = .unavailable
        }
    }

    func recoveryMessage(port: UInt16) -> String {
        switch self {
        case .portInUse:
            "Local port \(port) is already in use. Turn off Remote Access in another Toastty instance, or quit the app using this port, then turn Remote Access on here. Tailscale Serve setup cannot continue until this port is available."
        case .permissionDenied:
            "macOS denied access to local port \(port). Check your Mac’s security settings, then turn Remote Access on again. Tailscale Serve setup requires this local connection."
        case .unavailable:
            "Toastty could not open local port \(port). Turn Remote Access on again. If it still fails, restart this Toastty instance. Tailscale Serve setup requires this local connection."
        }
    }
}

@MainActor
protocol RemoteAccessGatewayServing: AnyObject {
    var onWebSocketCountsChanged: ((RemoteAccessWebSocketCounts) -> Void)? { get set }
    var onDeviceRevoked: ((UUID) -> Void)? { get set }
    var onListenerReady: ((UInt16) -> Void)? { get set }
    var onListenerFailed: ((RemoteAccessListenerFailure) -> Void)? { get set }

    func start(port: UInt16) throws
    func stop()
    func disconnectWebSockets(for deviceID: UUID)
    func disconnectAllWebSockets()
    func broadcast(_ message: RemoteGatewayStreamMessage)
    /// Gives each native client the live text of one conversation: state
    /// of which only the newest value counts. Returns the bytes of the
    /// message, or 0 when no native client is connected.
    @discardableResult
    func broadcastLiveText(_ liveText: RemoteConversationLiveText) -> Int
}

extension RemoteAccessGatewayServing {
    @discardableResult
    func broadcastLiveText(_: RemoteConversationLiveText) -> Int { 0 }
}

/// Loopback-only TCP listener for the remote-access gateway.
///
/// The server owns bytes and connection lifecycle; every routing,
/// authentication, origin, and rate-limit decision lives in the pure
/// `RemoteGatewayRequestHandler`. Tailscale Serve terminates HTTPS in front of
/// this listener — it never binds a non-loopback address, and the trusted
/// local automation socket is a different server entirely.
@MainActor
final class RemoteAccessGatewayServer: RemoteAccessGatewayServing {
    enum ServerError: Error {
        case invalidPort
    }

    private final class GatewayConnection {
        let id = UUID()
        let connection: NWConnection
        var buffer = Data()
        var admittedAttachmentUpload = false
        var checkedHeaders = false
        var isWebSocket = false
        var hasReceivedRequest = false
        var previewTask: Task<Void, Never>?
        var deviceID: UUID?
        var authKind: RemoteDeviceAuthKind?
        var requestTimeoutTask: Task<Void, Never>?
        var closeFallbackTask: Task<Void, Never>?
        var isClosing = false
        /// Frames handed to Network.framework that have not completed sending.
        /// A slow client that lets this grow past the bound is dropped rather
        /// than buffered without limit.
        var pendingSendCount = 0
        /// Live text frames that wait for the one before them to leave,
        /// at most one for each conversation: a newer frame takes the
        /// place of the one that waits. See `sendLiveFrame`.
        var waitingLiveFrames: [(conversationID: RemoteConversationID, rowEventIDs: [String], frame: Data)] = []
        /// Live text frames handed to Network.framework that have not
        /// completed sending. They do not count in `pendingSendCount`.
        var liveFramesInFlight = 0

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    static let maximumPendingSendsPerClient = 32
    static let defaultMaximumConnections = 64
    static let defaultRequestHeaderTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let defaultAttachmentUploadTimeoutNanoseconds: UInt64 = 120_000_000_000
    private static let closeFlushTimeoutNanoseconds: UInt64 = 1_000_000_000

    private let handler: RemoteGatewayRequestHandler
    private let maximumConnections: Int
    private let requestHeaderTimeoutNanoseconds: UInt64
    private let attachmentUploadTimeoutNanoseconds: UInt64
    private let queue = DispatchQueue(label: "toastty.remote-access.gateway")
    private var activePreviewCount = 0
    private var activeAttachmentConnectionID: UUID?
    private var listener: NWListener?
    private var connections: [UUID: GatewayConnection] = [:]
    private(set) var listeningPort: UInt16?

    var onWebSocketCountsChanged: ((RemoteAccessWebSocketCounts) -> Void)?
    var onDeviceRevoked: ((UUID) -> Void)?
    var onListenerReady: ((UInt16) -> Void)?
    var onListenerFailed: ((RemoteAccessListenerFailure) -> Void)?

    init(
        handler: RemoteGatewayRequestHandler,
        maximumConnections: Int = defaultMaximumConnections,
        requestHeaderTimeoutNanoseconds: UInt64 = defaultRequestHeaderTimeoutNanoseconds,
        attachmentUploadTimeoutNanoseconds: UInt64 = defaultAttachmentUploadTimeoutNanoseconds
    ) {
        self.handler = handler
        self.maximumConnections = max(1, maximumConnections)
        self.requestHeaderTimeoutNanoseconds = requestHeaderTimeoutNanoseconds
        self.attachmentUploadTimeoutNanoseconds = attachmentUploadTimeoutNanoseconds
        handler.onDeviceRevoked = { [weak self] deviceID in
            // Self-revocation mutates durable store state synchronously inside
            // the handler. Queue transport teardown so `handle` can return and
            // the successful HTTP response can be handed to Network.framework
            // before every stream for that device receives policy close 1008.
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.disconnectWebSockets(for: deviceID)
                self?.onDeviceRevoked?(deviceID)
            }
        }
    }

    var webSocketClientCount: Int {
        connections.values.filter { $0.isWebSocket && $0.isClosing == false }.count
    }

    var nativeWebSocketClientCount: Int {
        connections.values.filter {
            $0.isWebSocket && $0.isClosing == false && $0.authKind == .native
        }.count
    }

    private var webSocketCounts: RemoteAccessWebSocketCounts {
        RemoteAccessWebSocketCounts(
            total: webSocketClientCount,
            native: nativeWebSocketClientCount
        )
    }

    var attachmentUploadCountForTesting: Int { activeAttachmentConnectionID == nil ? 0 : 1 }

    var connectionCountForTesting: Int {
        connections.count
    }

    func start(port: UInt16) throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw ServerError.invalidPort
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: nwPort
        )
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                self?.accept(connection)
            }
        }
        self.listener = listener
        self.listeningPort = nil
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor [weak self, weak listener] in
                guard let self,
                      let listener,
                      self.listener === listener else {
                    return
                }
                switch state {
                case .ready:
                    self.listeningPort = port
                    self.onListenerReady?(port)
                    ToasttyLog.info(
                        "Remote access gateway listening",
                        category: .automation
                    )
                case .failed(let error):
                    self.listener = nil
                    self.listeningPort = nil
                    listener.cancel()
                    self.onListenerFailed?(RemoteAccessListenerFailure(error))
                    ToasttyLog.error(
                        "Remote access listener failed",
                        category: .automation
                    )
                case .cancelled:
                    self.listener = nil
                    self.listeningPort = nil
                default:
                    break
                }
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        stop(onListenerCancelled: nil)
    }

    /// Test/lifecycle seam for a deterministic same-port restart. Listener
    /// cancellation is asynchronous even though `cancel()` itself is not.
    func stopAndWaitForListenerCancellation() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stop(onListenerCancelled: {
                continuation.resume()
            })
        }
    }

    /// Immediately terminates subscriptions authenticated as one revoked
    /// device. Deleting the stored credential only protects future requests;
    /// active WebSockets must be closed separately.
    func disconnectWebSockets(for deviceID: UUID) {
        let matchingConnectionIDs = connections.values.compactMap { connection in
            (connection.isWebSocket || connection.previewTask != nil) && connection.deviceID == deviceID ? connection.id : nil
        }
        for connectionID in matchingConnectionIDs {
            guard let connection = connections[connectionID] else { continue }
            if connection.isWebSocket {
                beginClosing(connection, code: 1008)
            } else {
                drop(connectionID)
            }
        }
    }

    func disconnectAllWebSockets() {
        let connectionIDs = connections.values.filter(\.isWebSocket).map(\.id)
        for connectionID in connectionIDs {
            guard let connection = connections[connectionID] else { continue }
            beginClosing(connection, code: 1008)
        }
    }

    /// Sends one stream message to every connected WebSocket client.
    func broadcast(_ message: RemoteGatewayStreamMessage) {
        guard connections.values.contains(where: \.isWebSocket) else { return }
        guard let payload = try? ConversationEventCoding.makeEncoder().encode(message),
              let text = String(data: payload, encoding: .utf8) else {
            return
        }
        let frame = RemoteWebSocketFraming.encodeServerTextFrame(text)
        // A client must hear which row takes a live text's place before
        // it gets that row, so a waiting live frame that names a row of
        // this page goes first. Any other waiting live frame stays behind
        // the page.
        var page: ConversationEventPage?
        if case .conversationEvents(let events) = message { page = events }
        for connection in connections.values where connection.isWebSocket && connection.isClosing == false {
            if let page { sendWaitingLiveFrame(namingARowOf: page, to: connection) }
            sendFrame(frame, to: connection)
        }
    }

    @discardableResult
    func broadcastLiveText(_ liveText: RemoteConversationLiveText) -> Int {
        let clients = connections.values.filter {
            $0.isWebSocket && $0.isClosing == false && $0.authKind == .native
        }
        guard clients.isEmpty == false,
              let payload = try? ConversationEventCoding.makeEncoder().encode(
                  RemoteGatewayStreamMessage.conversationLiveText(liveText)
              ),
              let text = String(data: payload, encoding: .utf8) else {
            return 0
        }
        let frame = RemoteWebSocketFraming.encodeServerTextFrame(text)
        for connection in clients {
            sendLiveFrame(frame, of: liveText, to: connection)
        }
        return payload.count
    }

    // MARK: - Connection lifecycle

    private func stop(onListenerCancelled: (@MainActor @Sendable () -> Void)?) {
        let listener = listener
        self.listener = nil
        listeningPort = nil
        if let listener {
            if let onListenerCancelled {
                listener.stateUpdateHandler = { state in
                    guard case .cancelled = state else { return }
                    Task { @MainActor in
                        onListenerCancelled()
                    }
                }
            }
            listener.cancel()
        } else {
            onListenerCancelled?()
        }

        for connection in Array(connections.values) {
            if connection.isWebSocket {
                beginClosing(connection, code: 1001)
            } else {
                drop(connection.id)
            }
        }
    }

    private func accept(_ nwConnection: NWConnection) {
        guard connections.count < maximumConnections else {
            ToasttyLog.warning(
                "Rejected remote access connection at capacity",
                category: .automation,
                metadata: ["maximum_connections": "\(maximumConnections)"]
            )
            nwConnection.cancel()
            return
        }
        let connection = GatewayConnection(connection: nwConnection)
        let connectionID = connection.id
        connections[connectionID] = connection
        connection.requestTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.requestHeaderTimeoutNanoseconds ?? 0)
            } catch {
                return
            }
            guard let self,
                  self.connections[connectionID]?.isWebSocket == false else {
                return
            }
            self.drop(connectionID)
        }
        nwConnection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor [weak self] in
                    self?.drop(connectionID)
                }
            default:
                break
            }
        }
        nwConnection.start(queue: queue)
        receive(on: connectionID)
    }

    private func receive(on connectionID: UUID) {
        guard let connection = connections[connectionID] else { return }
        let maximumReceiveBytes = connection.checkedHeaders || connection.isWebSocket
            ? 64 * 1024
            : max(1, RemoteGatewayHTTPRequest.maximumHeaderBytes + 4 - connection.buffer.count)
        connection.connection.receive(minimumIncompleteLength: 1, maximumLength: maximumReceiveBytes) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let data, data.isEmpty == false {
                    self.handleReceivedData(data, connectionID: connectionID)
                }
                if isComplete || error != nil {
                    self.drop(connectionID)
                } else if self.connections[connectionID] != nil {
                    self.receive(on: connectionID)
                }
            }
        }
    }

    private func handleReceivedData(_ data: Data, connectionID: UUID) {
        guard let connection = connections[connectionID] else { return }
        guard !connection.hasReceivedRequest || connection.isWebSocket else { drop(connectionID); return }
        connection.buffer.append(data)
        if connection.isWebSocket {
            drainWebSocketFrames(connection)
        } else {
            drainHTTPRequest(connection)
        }
    }

    private func drainHTTPRequest(_ connection: GatewayConnection) {
        if !connection.checkedHeaders {
            switch RemoteGatewayHTTPRequest.parse(connection.buffer, headersOnly: true) {
            case .needMoreData: return
            case .invalid:
                sendPreviewResponse(.text(status: 400, reason: "Bad Request", "Malformed request"), connectionID: connection.id)
                connection.hasReceivedRequest = true
                return
            case .request(let head, _):
                connection.checkedHeaders = true
                if RemoteGatewayHTTPRequest.isAttachmentUploadPath(head.path) {
                    switch handler.authorizeAttachmentUpload(head, at: Date()) {
                    case .attachmentUploadAuthorized(let deviceID):
                        guard activeAttachmentConnectionID == nil else {
                            connection.hasReceivedRequest = true
                            sendPreviewResponse(.text(status: 503, reason: "Service Unavailable", "Another attachment upload is in progress"), connectionID: connection.id)
                            return
                        }
                        activeAttachmentConnectionID = connection.id
                        connection.admittedAttachmentUpload = true
                        connection.deviceID = deviceID
                        connection.authKind = .native
                        connection.requestTimeoutTask?.cancel()
                        let connectionID = connection.id
                        let timeout = attachmentUploadTimeoutNanoseconds
                        connection.requestTimeoutTask = Task { [weak self] in
                            do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                            self?.drop(connectionID)
                        }
                    case .respond(let response):
                        connection.hasReceivedRequest = true
                        sendPreviewResponse(response, connectionID: connection.id)
                        return
                    default:
                        drop(connection.id)
                        return
                    }
                }
            }
        }
        switch RemoteGatewayHTTPRequest.parse(connection.buffer) {
        case .needMoreData:
            if connection.buffer.count > RemoteGatewayHTTPRequest.maximumHeaderBytes + (connection.admittedAttachmentUpload ? RemoteAttachmentPolicy.maximumEncodedBodyBytes : RemoteGatewayHTTPRequest.maximumBodyBytes) {
                drop(connection.id)
            }

        case .invalid:
            let connectionID = connection.id
            let response = RemoteGatewayHTTPResponse.text(status: 400, reason: "Bad Request", "Malformed request")
            connection.connection.send(content: response.serialized(), completion: .contentProcessed { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.drop(connectionID)
                }
            })

        case .request(let request, _):
            let connectionID = connection.id
            connection.buffer.removeAll()
            connection.hasReceivedRequest = true
            switch handler.handle(request, at: Date()) {
            case .respond(let response):
                connection.connection.send(content: response.serialized(), completion: .contentProcessed { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.drop(connectionID)
                    }
                })

            case .attachmentUploadAuthorized:
                drop(connectionID)
            case .deferredAttachments(let deviceID, let body):
                guard connection.admittedAttachmentUpload else { drop(connectionID); return }
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Keep the admission slot until detached decoding/staging
                    // has unwound, even if the peer disconnects meanwhile.
                    defer {
                        if self.activeAttachmentConnectionID == connectionID { self.activeAttachmentConnectionID = nil }
                    }
                    let response = await self.handler.resolveAttachments(deviceID: deviceID, body: body)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredSessionStart(let deviceID, let startRequest):
                connection.deviceID = deviceID
                connection.authKind = .native
                // A launch waits for a new shell's first prompt, which can
                // outlast the timeout meant for reading a request.
                connection.requestTimeoutTask?.cancel()
                connection.requestTimeoutTask = nil
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let response = await self.handler.resolveSessionStart(deviceID: deviceID, request: startRequest)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredTaskAction(let deviceID, let actionRequest):
                connection.deviceID = deviceID
                connection.authKind = .native
                // An archive waits on git before it answers.
                connection.requestTimeoutTask?.cancel()
                connection.requestTimeoutTask = nil
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let response = await self.handler.resolveTaskAction(deviceID: deviceID, request: actionRequest)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredTaskArchiveCheck(let deviceID, let checkRequest):
                connection.deviceID = deviceID
                connection.authKind = .native
                connection.requestTimeoutTask?.cancel()
                connection.requestTimeoutTask = nil
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let response = await self.handler.resolveTaskArchiveCheck(deviceID: deviceID, request: checkRequest)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredSessionStartAttachments(let deviceID, let body):
                guard connection.admittedAttachmentUpload else { drop(connectionID); return }
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.activeAttachmentConnectionID == connectionID { self.activeAttachmentConnectionID = nil }
                    }
                    let response = await self.handler.resolveSessionStartAttachments(deviceID: deviceID, body: body) {
                        if self.activeAttachmentConnectionID == connectionID { self.activeAttachmentConnectionID = nil }
                        connection.requestTimeoutTask?.cancel()
                        connection.requestTimeoutTask = nil
                    }
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredTaskCreate(let deviceID, let createRequest):
                connection.deviceID = deviceID
                connection.authKind = .native
                // Saving copies the task's files, which can outlast the
                // timeout meant for reading a request.
                connection.requestTimeoutTask?.cancel()
                connection.requestTimeoutTask = nil
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let response = await self.handler.resolveTaskCreate(deviceID: deviceID, request: createRequest)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredTaskCreateAttachments(let deviceID, let body):
                guard connection.admittedAttachmentUpload else { drop(connectionID); return }
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.activeAttachmentConnectionID == connectionID { self.activeAttachmentConnectionID = nil }
                    }
                    let response = await self.handler.resolveTaskCreateAttachments(deviceID: deviceID, body: body) {
                        if self.activeAttachmentConnectionID == connectionID { self.activeAttachmentConnectionID = nil }
                        connection.requestTimeoutTask?.cancel()
                        connection.requestTimeoutTask = nil
                    }
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredCoordinatorSend(let deviceID, let sendRequest):
                connection.deviceID = deviceID
                connection.authKind = .native
                // Sending copies the message's files, which can outlast the
                // timeout meant for reading a request.
                connection.requestTimeoutTask?.cancel()
                connection.requestTimeoutTask = nil
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let response = await self.handler.resolveCoordinatorSend(deviceID: deviceID, request: sendRequest)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredCoordinatorSendAttachments(let deviceID, let body):
                guard connection.admittedAttachmentUpload else { drop(connectionID); return }
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.activeAttachmentConnectionID == connectionID { self.activeAttachmentConnectionID = nil }
                    }
                    let response = await self.handler.resolveCoordinatorSendAttachments(deviceID: deviceID, body: body) {
                        if self.activeAttachmentConnectionID == connectionID { self.activeAttachmentConnectionID = nil }
                        connection.requestTimeoutTask?.cancel()
                        connection.requestTimeoutTask = nil
                    }
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredPreview(let operation):
                guard activePreviewCount < 8 else {
                    RemotePreviewProvider.logFailure(
                        RemotePreviewError.busy, stage: .admission, request: operation.request,
                        context: nil)
                    sendPreviewResponse(operation.errorResponse(.busy), connectionID: connectionID)
                    return
                }
                connection.deviceID = operation.deviceID
                connection.authKind = .native
                activePreviewCount += 1
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.activePreviewCount -= 1 }
                    let response = await self.handler.resolvePreview(operation)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .deferredCoordinatorAttachmentImage(let deviceID, let imageRequest):
                // Images share the previews' limit: both read files off the
                // main thread.
                guard activePreviewCount < 8 else {
                    let body = (try? JSONEncoder().encode(RemoteCoordinatorAttachmentImageResponse(error: .busy))) ?? Data()
                    sendPreviewResponse(.json(body: body), connectionID: connectionID)
                    return
                }
                connection.deviceID = deviceID
                connection.authKind = .native
                // A full-size image can take a phone on a slow link longer to
                // download than the deadline for reading a request: it gets
                // the time an attachment upload gets.
                connection.requestTimeoutTask?.cancel()
                let timeout = attachmentUploadTimeoutNanoseconds
                connection.requestTimeoutTask = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                    self?.drop(connectionID)
                }
                activePreviewCount += 1
                connection.previewTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.activePreviewCount -= 1 }
                    let response = await self.handler.resolveCoordinatorAttachmentImage(
                        deviceID: deviceID, request: imageRequest)
                    guard !Task.isCancelled, self.connections[connectionID] != nil else { return }
                    self.sendPreviewResponse(response, connectionID: connectionID)
                }
            case .upgradeToWebSocket(let deviceID, let authKind, let upgradeResponseData):
                connection.requestTimeoutTask?.cancel()
                connection.requestTimeoutTask = nil
                connection.deviceID = deviceID
                connection.authKind = authKind
                connection.isWebSocket = true
                connection.connection.send(content: upgradeResponseData, completion: .contentProcessed { _ in })
                onWebSocketCountsChanged?(webSocketCounts)
            }
        }
    }

    private func sendPreviewResponse(_ response: RemoteGatewayHTTPResponse, connectionID: UUID) {
        guard let connection = connections[connectionID] else { return }
        connection.connection.send(content: response.serialized(), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor [weak self] in self?.drop(connectionID) }
        })
    }

    private func drainWebSocketFrames(_ connection: GatewayConnection) {
        while true {
            switch RemoteWebSocketFraming.decodeClientFrame(connection.buffer) {
            case .needMoreData:
                return

            case .invalid:
                beginClosing(connection, code: 1002)
                return

            case .frame(let frame, let consumedBytes):
                connection.buffer.removeFirst(consumedBytes)
                switch frame.opcode {
                case .ping:
                    sendFrame(RemoteWebSocketFraming.encodeServerFrame(opcode: .pong, payload: frame.payload), to: connection)
                case .close:
                    if connection.isClosing {
                        // Server-initiated close is complete only after the
                        // peer acknowledges it with its own close frame.
                        drop(connection.id)
                    } else {
                        // Reply to a peer-initiated close, then leave the
                        // receive side alive until EOF or the bounded fallback.
                        beginClosing(connection, code: 1000)
                    }
                    return
                case .text, .binary, .pong, .continuation:
                    // v0 clients have nothing to say; ignore.
                    break
                }
            }
        }
    }

    private func sendFrame(_ frame: Data, to connection: GatewayConnection) {
        guard connection.isClosing == false else { return }
        guard connection.pendingSendCount < Self.maximumPendingSendsPerClient else {
            ToasttyLog.warning(
                "Dropping slow remote access client",
                category: .automation,
                metadata: ["device_id": connection.deviceID?.uuidString ?? "-"]
            )
            drop(connection.id)
            return
        }
        let connectionID = connection.id
        connection.pendingSendCount += 1
        connection.connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.connections[connectionID]?.pendingSendCount -= 1
            }
        })
    }

    // Live text is state of which only the newest value counts, and a
    // client that reads slowly must not lose its connection or wait for
    // its events because of it. So a connection has one live frame on its
    // way at a time, and the newest frame of each conversation waits
    // behind it. These frames stay out of `pendingSendCount`: they never
    // make the server drop a client.

    private func sendLiveFrame(_ frame: Data, of liveText: RemoteConversationLiveText, to connection: GatewayConnection) {
        guard connection.isClosing == false else { return }
        let waiting = (liveText.conversationID, liveText.text?.rowEventIDs ?? [], frame)
        if let index = connection.waitingLiveFrames.firstIndex(where: { $0.conversationID == liveText.conversationID }) {
            connection.waitingLiveFrames[index] = waiting
        } else if connection.liveFramesInFlight > 0 {
            connection.waitingLiveFrames.append(waiting)
        } else {
            writeLiveFrame(frame, to: connection)
        }
    }

    /// Sends the waiting live frame that names a row of `page` now, in
    /// front of the page.
    private func sendWaitingLiveFrame(namingARowOf page: ConversationEventPage, to connection: GatewayConnection) {
        guard connection.isClosing == false,
              let index = connection.waitingLiveFrames.firstIndex(where: { waiting in
                  waiting.conversationID == page.conversationID
                      && page.events.contains { waiting.rowEventIDs.contains($0.eventID) }
              }) else {
            return
        }
        writeLiveFrame(connection.waitingLiveFrames.remove(at: index).frame, to: connection)
    }

    private func writeLiveFrame(_ frame: Data, to connection: GatewayConnection) {
        let connectionID = connection.id
        connection.liveFramesInFlight += 1
        connection.connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let connection = self.connections[connectionID] else { return }
                connection.liveFramesInFlight -= 1
                guard connection.liveFramesInFlight == 0, connection.isClosing == false,
                      connection.waitingLiveFrames.isEmpty == false else { return }
                self.writeLiveFrame(connection.waitingLiveFrames.removeFirst().frame, to: connection)
            }
        })
    }

    private func beginClosing(_ connection: GatewayConnection, code: UInt16) {
        guard connections[connection.id] === connection,
              connection.isClosing == false else {
            return
        }
        connection.isClosing = true
        connection.requestTimeoutTask?.cancel()
        connection.requestTimeoutTask = nil
        onWebSocketCountsChanged?(webSocketCounts)

        let connectionID = connection.id
        connection.closeFallbackTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.closeFlushTimeoutNanoseconds)
            } catch {
                return
            }
            self?.drop(connectionID)
        }
        connection.connection.send(
            content: RemoteWebSocketFraming.encodeServerCloseFrame(code: code),
            completion: .contentProcessed { [weak self] error in
                // `contentProcessed(nil)` means Network.framework accepted the
                // bytes, not that the peer received or acknowledged the close.
                // Keep receiving so the WebSocket handshake can complete.
                guard error != nil else { return }
                Task { @MainActor [weak self] in
                    self?.drop(connectionID)
                }
            }
        )
    }

    private func drop(_ connectionID: UUID) {
        guard let connection = connections.removeValue(forKey: connectionID) else { return }
        if activeAttachmentConnectionID == connectionID, connection.previewTask == nil { activeAttachmentConnectionID = nil }
        connection.previewTask?.cancel()
        connection.previewTask = nil
        connection.requestTimeoutTask?.cancel()
        connection.requestTimeoutTask = nil
        connection.closeFallbackTask?.cancel()
        connection.closeFallbackTask = nil
        let wasWebSocket = connection.isWebSocket
        let wasAlreadyRemovedFromCount = connection.isClosing
        connection.connection.cancel()
        if wasWebSocket && wasAlreadyRemovedFromCount == false {
            onWebSocketCountsChanged?(webSocketCounts)
        }
    }
}
