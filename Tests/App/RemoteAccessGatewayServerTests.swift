import RemoteProtocol
import CoreState
import Foundation
import Network
import Testing
@testable import ToasttyApp

#if os(Linux)
private let runsOnCorelibsFoundation = true
#else
private let runsOnCorelibsFoundation = false
#endif

@MainActor
struct RemoteAccessGatewayServerTests {
    private struct FixedFacade: RemoteSessionFacade {
        let snapshot: RemoteSessionListSnapshot

        func sessionList(at date: Date) -> RemoteSessionListSnapshot {
            snapshot
        }

        func conversationSnapshot(for conversationID: RemoteConversationID, at date: Date) -> RemoteConversationSnapshot? {
            nil
        }

        func conversationEvents(
            for conversationID: RemoteConversationID,
            after cursor: ConversationEventCursor?,
            limit: Int
        ) -> ConversationEventPageOutcome {
            .conversationNotFound
        }
    }

    private struct Harness {
        let server: RemoteAccessGatewayServer
        let deviceStore: RemoteDeviceStore
        let auditLog: RemoteAccessAuditLog
        let port: UInt16
        let origin: String

        var baseURL: URL {
            URL(string: "http://127.0.0.1:\(port)")!
        }
    }

    private struct NativePairing {
        var credential: String
        var offer: RemoteNativePairingOffer
        var tailscaleLogin: String
    }

    private enum HarnessError: Error {
        case listenerFailed(UInt16)
        case listenerTimedOut(UInt16)
        case transportUnreachable(UInt16)
    }

    private static func makeSnapshot() -> RemoteSessionListSnapshot {
        RemoteSessionListSnapshot(
            projectionRunID: RemoteProjectionRunID(),
            conversations: [
                RemoteConversationSummary(
                    conversationID: RemoteConversationID(),
                    provider: .codex,
                    title: "Demo session",
                    placement: RemoteConversationPlacement(workspaceID: UUID(), workspaceTitle: "Workspace 1", panelID: UUID()),
                    cwd: "/tmp/demo",
                    state: .working,
                    statusDetail: "Indexing the workspace",
                    inputAvailability: .unavailable(reason: .unknownProviderState),
                    latestSequence: 0,
                    updatedAt: Date(timeIntervalSince1970: 1_786_300_000)
                ),
            ],
            generatedAt: Date(timeIntervalSince1970: 1_786_300_000)
        )
    }

    private static func startHarness(
        maximumConnections: Int = RemoteAccessGatewayServer.defaultMaximumConnections,
        requestHeaderTimeoutNanoseconds: UInt64 = RemoteAccessGatewayServer.defaultRequestHeaderTimeoutNanoseconds,
        attachmentUploadTimeoutNanoseconds: UInt64 = RemoteAccessGatewayServer.defaultAttachmentUploadTimeoutNanoseconds,
        previewHandler: (@MainActor (RemoteGatewayPreviewOperation) async -> RemoteGatewayHTTPResponse)? = nil,
        attachmentSendHandler: (@MainActor (RemoteMessageSendRequest, RemoteDeviceRecord) async -> RemoteMessageSendResult)? = nil,
        sessionStartHandler: (@MainActor (RemoteSessionStartRequest, RemoteDeviceRecord) async -> RemoteSessionStartResult)? = nil,
        taskCreateHandler: (@MainActor (RemoteTaskCreateRequest, RemoteDeviceRecord) async -> RemoteTaskCreateResult)? = nil,
        onListenerFailure: ((RemoteAccessListenerFailure) -> Void)? = nil,
        candidatePort: (Int) -> UInt16 = { _ in UInt16.random(in: 49500..<64000) }
    ) async throws -> Harness {
        let deviceStore = RemoteDeviceStore(fileURL: nil)
        var lastError: Error?
        for attempt in 0..<10 {
            try Task.checkCancellation()
            let candidate = candidatePort(attempt)
            let origin = "http://127.0.0.1:\(candidate)"
            let auditLog = RemoteAccessAuditLog(fileURL: nil)
            let handler = RemoteGatewayRequestHandler(
                deviceStore: deviceStore,
                auditLog: auditLog,
                facade: FixedFacade(snapshot: makeSnapshot()),
                configuration: RemoteGatewayConfiguration(
                    allowedOrigins: [origin],
                    staticResources: [
                        "/index.html": RemoteGatewayStaticResource(
                            contentType: "text/html; charset=utf-8",
                            data: Data("<html>remote</html>".utf8)
                        ),
                    ]
                )
            )
            handler.previewHandler = previewHandler
            handler.attachmentSendHandler = attachmentSendHandler
            handler.sessionStartHandler = sessionStartHandler
            handler.taskCreateHandler = taskCreateHandler
            let server = RemoteAccessGatewayServer(
                handler: handler,
                maximumConnections: maximumConnections,
                requestHeaderTimeoutNanoseconds: requestHeaderTimeoutNanoseconds,
                attachmentUploadTimeoutNanoseconds: attachmentUploadTimeoutNanoseconds
            )
            var listenerFailed = false
            var isReady = false
            server.onListenerFailed = { failure in
                listenerFailed = true
                onListenerFailure?(failure)
            }
            defer {
                server.onListenerFailed = nil
                if !isReady { server.stop() }
            }
            do {
                try server.start(port: candidate)
            } catch {
                lastError = error
                continue
            }

            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while server.listeningPort != candidate {
                try Task.checkCancellation()
                if listenerFailed { break }
                // Only a reported setup failure selects another port. A listener
                // that never resolves must fail the test instead of being retried.
                guard clock.now < deadline else {
                    throw HarnessError.listenerTimedOut(candidate)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try Task.checkCancellation()
            if listenerFailed {
                lastError = HarnessError.listenerFailed(candidate)
                continue
            }
            isReady = true
            return Harness(
                server: server,
                deviceStore: deviceStore,
                auditLog: auditLog,
                port: candidate,
                origin: origin
            )
        }
        throw lastError ?? RemoteAccessGatewayServer.ServerError.invalidPort
    }

    private static func awaitListening(_ harness: Harness) async throws {
        var request = URLRequest(url: harness.baseURL.appending(path: "/"))
        request.timeoutInterval = 2
        for _ in 0..<40 {
            do {
                _ = try await URLSession.shared.data(for: request)
                return
            } catch {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        throw HarnessError.transportUnreachable(harness.port)
    }

    private static func pairDevice(_ harness: Harness, name: String = "Test phone") async throws -> String {
        let code = harness.deviceStore.issuePairingCode(at: Date())
        var request = URLRequest(url: harness.baseURL.appending(path: "/api/pair"))
        request.httpMethod = "POST"
        request.setValue(harness.origin, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try ConversationEventCoding.makeEncoder().encode(RemoteGatewayPairRequest(
            code: code.code,
            deviceName: name
        ))
        let (_, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        let setCookie = try #require(http.value(forHTTPHeaderField: "Set-Cookie"))
        let token = try #require(
            setCookie.split(separator: ";").first?
                .split(separator: "=", maxSplits: 1).last
                .map(String.init)
        )
        return "\(RemoteGatewayProtocol.credentialCookieName)=\(token)"
    }

    @Test func occupiedCandidatePortRetriesBeforePairingWithItsOwnStore() async throws {
        let first = try await Self.startHarness()
        defer { first.server.stop() }
        try await Self.awaitListening(first)

        var attemptedPorts: [UInt16] = []
        var failures: [RemoteAccessListenerFailure] = []
        let second = try await Self.startHarness(onListenerFailure: { failures.append($0) }, candidatePort: { attempt in
            let port = attempt == 0 ? first.port : UInt16.random(in: 49500..<64000)
            attemptedPorts.append(port)
            return port
        })
        defer { second.server.stop() }
        #expect(failures.first == .portInUse)
        #expect(attemptedPorts.first == first.port)
        #expect(attemptedPorts.count > 1)
        #expect(second.port != first.port)
        #expect(second.server.listeningPort == second.port)
        try await Self.awaitListening(second)
        _ = try await Self.pairDevice(second, name: "Second phone")
        #expect(second.deviceStore.devices.map(\.name) == ["Second phone"])
        #expect(first.deviceStore.devices.isEmpty)
    }

    @Test func occupiedCandidatePortsFailWithoutReturningAnotherServersHarness() async throws {
        let first = try await Self.startHarness()
        defer { first.server.stop() }
        try await Self.awaitListening(first)

        do {
            let unexpected = try await Self.startHarness(candidatePort: { _ in first.port })
            unexpected.server.stop()
            Issue.record("Expected listener setup to fail when every candidate port is occupied")
        } catch HarnessError.listenerFailed(let port) {
            #expect(port == first.port)
        }
        _ = try await Self.pairDevice(first, name: "Original phone")
        #expect(first.deviceStore.devices.map(\.name) == ["Original phone"])
    }

    @Test func nativePreviewAndResourceUseDeferredLoopbackTransport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-preview-http-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let entry = directory.appendingPathComponent("index.html")
        try Data("<h1>Preview</h1>".utf8).write(to: entry)
        try Data("body { color: red; }".utf8).write(to: directory.appendingPathComponent("style.css"))
        let context = RemotePreviewContext(title: "HTML", source: .file(reference: entry.path, recordedCWD: nil, openPaths: [entry.path], format: nil, isTranscriptLinked: false))
        let harness = try await Self.startHarness(previewHandler: { operation in
            let work = Task.detached { try RemotePreviewProvider.response(operation: operation, context: context) }
            do { return try await work.value } catch { return operation.errorResponse(.missing) }
        })
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let session = Self.cookieFreeEphemeralSession()
        defer { session.invalidateAndCancel() }
        let target = RemotePreviewTarget.panel(workspaceID: UUID(), panelID: UUID())
        var request = URLRequest(url: harness.baseURL.appending(path: "/api/preview.get"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(native.credential)", forHTTPHeaderField: "Authorization")
        request.setValue(native.tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
        request.httpBody = try JSONEncoder().encode(RemotePreviewRequest(target: target))
        let (body, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        guard case .html(let html) = try JSONDecoder().decode(RemotePreviewResponse.self, from: body).content else {
            Issue.record("Expected HTML through the deferred server pipeline")
            return
        }
        #expect(html.html == "<h1>Preview</h1>")
        request.url = harness.baseURL.appending(path: "/api/preview.resource.get")
        request.httpBody = try JSONEncoder().encode(RemoteHTMLResourceRequest(target: target, expectedSourcePath: html.sourcePath, relativePath: "style.css"))
        let (resourceBody, resourceResponse) = try await session.data(for: request)
        #expect((resourceResponse as? HTTPURLResponse)?.statusCode == 200)
        let resource = try JSONDecoder().decode(RemoteHTMLResourceResponse.self, from: resourceBody)
        #expect(resource.mimeType == "text/css")
        #expect(resource.data == Data("body { color: red; }".utf8))
    }

    @Test func previewTimeoutCancelsConnectionOwnedTask() async throws {
        var wasCancelled = false
        let harness = try await Self.startHarness(requestHeaderTimeoutNanoseconds: 300_000_000, previewHandler: { operation in
            do { try await Task.sleep(for: .seconds(10)) } catch { wasCancelled = Task.isCancelled }
            return operation.errorResponse(.missing)
        })
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let session = Self.cookieFreeEphemeralSession()
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: harness.baseURL.appending(path: "/api/preview.get"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(native.credential)", forHTTPHeaderField: "Authorization")
        request.setValue(native.tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
        request.httpBody = try JSONEncoder().encode(RemotePreviewRequest(target: .panel(workspaceID: UUID(), panelID: UUID())))
        _ = try? await session.data(for: request)
        for _ in 0..<20 where !wasCancelled { try await Task.sleep(for: .milliseconds(20)) }
        #expect(wasCancelled)
    }

    private static func pairNativeDevice(
        _ harness: Harness,
        name: String = "Native phone",
        tailscaleLogin: String = "person@example.com"
    ) async throws -> NativePairing {
        let offer = try harness.deviceStore.issueNativePairingOffer(
            gatewayURL: URL(string: "https://toastty-test.tailnet.ts.net")!,
            at: Date()
        )
        var request = URLRequest(url: harness.baseURL.appending(path: "/v1/native-pairing/exchange"))
        request.httpMethod = "POST"
        request.setValue(tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try ConversationEventCoding.makeEncoder().encode(
            RemoteGatewayNativePairingExchangeRequest(
                deviceName: name,
                offerID: offer.id,
                secret: offer.qrPayload.secret
            )
        )
        // Keep the trusted-loopback native transport fixture independent from
        // the process-wide cookie jar. A browser credential from an earlier
        // test must not change native Bearer authentication precedence.
        let session = cookieFreeEphemeralSession()
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let credential = try ConversationEventCoding.makeDecoder().decode(
            RemoteGatewayNativePairingExchangeResponse.self,
            from: data
        ).credential
        return NativePairing(
            credential: credential,
            offer: offer,
            tailscaleLogin: tailscaleLogin
        )
    }

    private static func cookieFreeEphemeralSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        return URLSession(configuration: configuration)
    }

    private static func expectPolicyClose(_ sockets: [URLSessionWebSocketTask]) async throws {
        for socket in sockets {
            do {
                _ = try await socket.receive()
                Issue.record("Expected the WebSocket receive loop to terminate")
            } catch {
                // URLSession reports a peer close by terminating the active
                // receive. The exact close code remains the assertion below,
                // so a transport reset cannot satisfy this helper.
            }
            #expect(socket.closeCode == URLSessionWebSocketTask.CloseCode.policyViolation)
        }
    }

    // The Linux gateway itself does not depend on libcurl's WebSocket
    // support. Use the existing native socket fixture there so these tests
    // also exercise the wire protocol on Ubuntu 24.04's system libcurl.
    #if os(Linux)
    private typealias GatewayWebSocket = RawWebSocketClient
    #else
    private typealias GatewayWebSocket = URLSessionWebSocketTask
    #endif

    private static func connectGatewayWebSocket(_ request: URLRequest) async throws -> GatewayWebSocket {
        #if os(Linux)
        let url = try #require(request.url)
        let port = try #require(url.port.flatMap { UInt16(exactly: $0) })
        return try await RawWebSocketClient.connect(
            port: port, path: url.path, headers: request.allHTTPHeaderFields ?? [:]
        )
        #else
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.resume()
        return socket
        #endif
    }

    private static func closeGatewayWebSocket(_ socket: GatewayWebSocket) {
        #if os(Linux)
        socket.close()
        #else
        socket.cancel(with: .goingAway, reason: nil)
        #endif
    }

    private static func expectGatewayText(_ socket: GatewayWebSocket) async throws {
        _ = try await receiveGatewayText(socket)
    }

    private static func receiveGatewayText(_ socket: GatewayWebSocket) async throws -> String {
        #if os(Linux)
        if case .text(let text) = try await socket.receiveFrame() { return text }
        #else
        if case .string(let text) = try await socket.receive() { return text }
        #endif
        Issue.record("Expected a WebSocket text frame")
        throw HarnessError.transportUnreachable(0)
    }

    private static func expectGatewayPolicyClose(_ sockets: [GatewayWebSocket]) async throws {
        #if os(Linux)
        for socket in sockets {
            #expect(try await socket.receiveFrame() == .close(code: 1008))
        }
        #else
        try await expectPolicyClose(sockets)
        #endif
    }

    @Test func servesStaticClientAndSessionListOverTCP() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)

        // Static index.
        let (indexData, indexResponse) = try await URLSession.shared.data(from: harness.baseURL)
        #expect((indexResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: indexData, encoding: .utf8) == "<html>remote</html>")

        // Unauthenticated session list is rejected.
        var unauthenticated = URLRequest(url: harness.baseURL.appending(path: "/api/sessions"))
        unauthenticated.setValue(nil, forHTTPHeaderField: "Cookie")
        let (_, unauthenticatedResponse) = try await URLSession.shared.data(for: unauthenticated)
        #expect((unauthenticatedResponse as? HTTPURLResponse)?.statusCode == 401)

        // Pair, then read the snapshot.
        let cookie = try await Self.pairDevice(harness)
        var authenticated = URLRequest(url: harness.baseURL.appending(path: "/api/sessions"))
        authenticated.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (sessionData, sessionResponse) = try await URLSession.shared.data(for: authenticated)
        #expect((sessionResponse as? HTTPURLResponse)?.statusCode == 200)
        let decoded = try ConversationEventCoding.makeDecoder().decode(RemoteGatewaySessionListResponse.self, from: sessionData)
        #expect(decoded.snapshot.conversations.first?.title == "Demo session")
        #expect(decoded.snapshot.conversations.first?.statusDetail == "Indexing the workspace")
    }

    @Test(.disabled(if: runsOnCorelibsFoundation, "corelibs URLSessionWebSocketTask misses server closes; see LinuxGatewayWebSocketTests")) func webSocketSubscribeReceivesBroadcasts() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let cookie = try await Self.pairDevice(harness)

        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(harness.port)/api/subscribe")!)
        request.setValue(harness.origin, forHTTPHeaderField: "Origin")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }

        // Wait until the server registers the subscriber, then broadcast.
        for _ in 0..<40 where harness.server.webSocketClientCount == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(harness.server.webSocketClientCount == 1)
        #expect(harness.server.nativeWebSocketClientCount == 0)
        harness.server.broadcast(.sessionList(Self.makeSnapshot()))

        let message = try await socket.receive()
        guard case .string(let text) = message else {
            Issue.record("Expected text frame, got \(message)")
            return
        }
        let decoded = try ConversationEventCoding.makeDecoder().decode(
            RemoteGatewayStreamMessage.self,
            from: Data(text.utf8)
        )
        guard case .sessionList(let snapshot) = decoded else {
            Issue.record("Expected session list message")
            return
        }
        #expect(snapshot.conversations.first?.title == "Demo session")
        #expect(snapshot.conversations.first?.statusDetail == "Indexing the workspace")
    }

    /// Loopback transport coverage only. Local processes are inside the host
    /// trust boundary and can forge Serve headers; this does not substitute
    /// for the separate live Tailscale Serve identity validation.
    @Test func loopbackNativeBearerAuthenticatesRESTAndWebSocketWithoutBrowserOrigin() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let login = "native-person@example.com"
        let pairing = try await Self.pairNativeDevice(harness, tailscaleLogin: login)
        let credential = pairing.credential

        var sessions = URLRequest(url: harness.baseURL.appending(path: "/api/sessions"))
        sessions.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        sessions.setValue(login, forHTTPHeaderField: "Tailscale-User-Login")
        let (data, response) = try await URLSession.shared.data(for: sessions)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try ConversationEventCoding.makeDecoder().decode(
            RemoteGatewaySessionListResponse.self,
            from: data
        ).snapshot.conversations.first?.title == "Demo session")

        var subscribe = URLRequest(url: URL(string: "ws://127.0.0.1:\(harness.port)/api/subscribe")!)
        subscribe.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        subscribe.setValue(login, forHTTPHeaderField: "Tailscale-User-Login")
        let socket = try await Self.connectGatewayWebSocket(subscribe)
        defer { Self.closeGatewayWebSocket(socket) }

        for _ in 0..<40 where harness.server.webSocketClientCount == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(harness.server.webSocketClientCount == 1)
        #expect(harness.server.nativeWebSocketClientCount == 1)
        harness.server.broadcast(.sessionList(Self.makeSnapshot()))
        try await Self.expectGatewayText(socket)
    }

    @Test func nativeGatewayAuditOmitsCredentialsOfferIdentityAndConversationContent() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let pairing = try await Self.pairNativeDevice(
            harness,
            name: "Native phone",
            tailscaleLogin: "secret-login@example.com"
        )

        var sessions = URLRequest(url: harness.baseURL.appending(path: "/api/sessions"))
        sessions.setValue("Bearer \(pairing.credential)", forHTTPHeaderField: "Authorization")
        sessions.setValue(pairing.tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
        _ = try await URLSession.shared.data(for: sessions)

        let encodedAudit = try String(
            decoding: ConversationEventCoding.makeEncoder().encode(harness.auditLog.recentEntries()),
            as: UTF8.self
        )
        let forbiddenValues = [
            pairing.credential,
            pairing.offer.id.uuidString,
            pairing.offer.qrPayload.secret,
            pairing.offer.fallbackCode,
            pairing.tailscaleLogin,
            pairing.offer.qrPayload.gatewayURL.host ?? "toastty-test.tailnet.ts.net",
            "/tmp/demo",
            "Demo session",
            "Indexing the workspace",
            "prompt contents",
            "transcript contents",
        ]
        for value in forbiddenValues {
            #expect(encodedAudit.contains(value) == false)
        }
    }

    /// Exercises the real handler callback -> deferred server sweep path over
    /// loopback. The trusted-local header caveat from the test above applies.
    @Test func loopbackNativeSelfRevokeRespondsThenSweepsEveryDeviceSocket() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let login = "self-revoke@example.com"
        let credential = try await Self.pairNativeDevice(harness, tailscaleLogin: login).credential
        var sockets: [GatewayWebSocket] = []
        defer { sockets.forEach { Self.closeGatewayWebSocket($0) } }
        for _ in 0..<2 {
            let request = Self.nativeWebSocketRequest(harness, credential: credential, tailscaleLogin: login)
            sockets.append(try await Self.connectGatewayWebSocket(request))
        }

        for _ in 0..<40 where harness.server.webSocketClientCount < 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(harness.server.webSocketClientCount == 2)

        var revoke = URLRequest(url: harness.baseURL.appending(path: "/v1/native-device/revoke"))
        revoke.httpMethod = "POST"
        revoke.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        revoke.setValue(login, forHTTPHeaderField: "Tailscale-User-Login")
        revoke.setValue("application/json", forHTTPHeaderField: "Content-Type")
        revoke.httpBody = try ConversationEventCoding.makeEncoder().encode(
            RemoteGatewayRevokeCurrentDeviceRequest()
        )
        let (responseData, response) = try await URLSession.shared.data(for: revoke)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let revoked = try ConversationEventCoding.makeDecoder().decode(
            RemoteGatewayRevokeCurrentDeviceResponse.self,
            from: responseData
        )
        #expect(harness.deviceStore.devices.first(where: { $0.id == revoked.revokedDeviceID })?.isRevoked == true)

        try await Self.expectGatewayPolicyClose(sockets)
        for _ in 0..<40 where harness.server.webSocketClientCount != 0 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(harness.server.webSocketClientCount == 0)
    }

    @Test func disconnectingDeviceClosesItsActiveWebSocket() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let cookie = try await Self.pairDevice(harness)
        let deviceID = try #require(harness.deviceStore.devices.first?.id)

        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(harness.port)/api/subscribe")!)
        request.setValue(harness.origin, forHTTPHeaderField: "Origin")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        let socket = try await Self.connectGatewayWebSocket(request)
        defer { Self.closeGatewayWebSocket(socket) }

        for _ in 0..<40 where harness.server.webSocketClientCount == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(harness.server.webSocketClientCount == 1)

        #expect(try harness.deviceStore.revokeDevice(deviceID, at: Date()))
        #expect(try harness.deviceStore.revokeDevice(deviceID, at: Date()) == false)
        harness.server.disconnectWebSockets(for: deviceID)
        try await Self.expectGatewayPolicyClose([socket])
        #expect(harness.server.webSocketClientCount == 0)
    }

    @Test(.disabled(if: runsOnCorelibsFoundation, "corelibs URLSessionWebSocketTask misses server closes; see LinuxGatewayWebSocketTests")) func disconnectingDeviceSweepsAllMatchingSocketsAndIsolatesOtherDevice() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let firstCookie = try await Self.pairDevice(harness, name: "First phone")
        let firstDeviceID = try #require(harness.deviceStore.devices.first(where: { $0.name == "First phone" })?.id)
        let secondCookie = try await Self.pairDevice(harness, name: "Second phone")

        let firstSockets = (0..<2).map { _ in
            Self.makeWebSocket(harness, cookie: firstCookie)
        }
        let secondSocket = Self.makeWebSocket(harness, cookie: secondCookie)
        let allSockets = firstSockets + [secondSocket]
        allSockets.forEach { $0.resume() }
        defer {
            allSockets.forEach {
                $0.cancel(with: URLSessionWebSocketTask.CloseCode.goingAway, reason: nil)
            }
        }

        for _ in 0..<40 where harness.server.webSocketClientCount < 3 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(harness.server.webSocketClientCount == 3)

        #expect(try harness.deviceStore.revokeDevice(firstDeviceID, at: Date()))
        harness.server.disconnectWebSockets(for: firstDeviceID)
        try await Self.expectPolicyClose(firstSockets)
        #expect(harness.server.webSocketClientCount == 1)

        harness.server.broadcast(.sessionList(Self.makeSnapshot()))
        let message = try await secondSocket.receive()
        guard case .string = message else {
            Issue.record("Expected the other device to remain subscribed")
            return
        }
    }

    @Test(.disabled(if: runsOnCorelibsFoundation, "corelibs URLSessionWebSocketTask misses server closes; see LinuxGatewayWebSocketTests")) func disconnectAllSweepsEveryDeviceSocket() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let firstCookie = try await Self.pairDevice(harness, name: "First phone")
        let nativePairing = try await Self.pairNativeDevice(
            harness,
            name: "Native phone",
            tailscaleLogin: "revoke-all@example.com"
        )
        let sockets = [
            Self.makeWebSocket(harness, cookie: firstCookie),
            Self.makeWebSocket(harness, cookie: firstCookie),
            Self.makeNativeWebSocket(
                harness,
                credential: nativePairing.credential,
                tailscaleLogin: nativePairing.tailscaleLogin
            ),
        ]
        sockets.forEach { $0.resume() }
        defer {
            sockets.forEach {
                $0.cancel(with: URLSessionWebSocketTask.CloseCode.goingAway, reason: nil)
            }
        }

        for _ in 0..<40 where harness.server.webSocketClientCount < 3 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(harness.server.webSocketClientCount == 3)

        try harness.deviceStore.revokeAllDevices(at: Date())
        harness.server.disconnectAllWebSockets()
        try await Self.expectPolicyClose(sockets)
        #expect(harness.server.webSocketClientCount == 0)
        let allDevicesRevoked: Bool = harness.deviceStore.devices.allSatisfy(\.isRevoked)
        #expect(allDevicesRevoked)
    }

    @Test(.disabled(if: runsOnCorelibsFoundation, "corelibs URLSessionWebSocketTask misses server closes; see LinuxGatewayWebSocketTests")) func sendScopeDowngradeKeepsReadSocketAliveAndRejectsSendImmediately() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let cookie = try await Self.pairDevice(harness)
        let deviceID = try #require(harness.deviceStore.devices.first?.id)
        let socket = Self.makeWebSocket(harness, cookie: cookie)
        socket.resume()
        defer {
            socket.cancel(with: URLSessionWebSocketTask.CloseCode.goingAway, reason: nil)
        }

        for _ in 0..<40 where harness.server.webSocketClientCount == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(harness.server.webSocketClientCount == 1)
        let didUpdateScopes = try harness.deviceStore.setScopes([.read], forDevice: deviceID)
        #expect(didUpdateScopes)

        var send = URLRequest(url: harness.baseURL.appending(path: "/api/conversation.message.send"))
        send.httpMethod = "POST"
        send.setValue(harness.origin, forHTTPHeaderField: "Origin")
        send.setValue(cookie, forHTTPHeaderField: "Cookie")
        send.setValue("application/json", forHTTPHeaderField: "Content-Type")
        send.httpBody = try ConversationEventCoding.makeEncoder().encode(RemoteMessageSendRequest(
            conversationID: RemoteConversationID(),
            clientRequestID: "request-1",
            expectedInputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
            text: "Do not log this prompt"
        ))
        let (responseData, response) = try await URLSession.shared.data(for: send)
        #expect((response as? HTTPURLResponse)?.statusCode == 403)
        #expect(try ConversationEventCoding.makeDecoder().decode(RemoteMessageSendResult.self, from: responseData) == .rejected(reason: .sendScopeDenied))
        #expect(harness.server.webSocketClientCount == 1)

        harness.server.broadcast(.sessionList(Self.makeSnapshot()))
        guard case .string = try await socket.receive() else {
            Issue.record("Expected read stream to survive a send-scope downgrade")
            return
        }
    }


    @Test func attachmentUploadTraversesAuthenticatedLoopbackAndPreservesBytes() async throws {
        var received: RemoteMessageSendRequest?
        let harness = try await Self.startHarness(attachmentSendHandler: { request, _ in
            received = request
            return .accepted(epoch: request.expectedInputEpoch)
        })
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let send = RemoteMessageSendRequest(conversationID: RemoteConversationID(), clientRequestID: "large-wire-send",
            expectedInputEpoch: .init(bindingID: UUID(), counter: 3), text: "Read this file",
            attachments: [.init(filename: "large.txt", data: Data(repeating: 65, count: 200_000))])
        var request = URLRequest(url: harness.baseURL.appending(path: RemoteAttachmentPolicy.sendPath))
        request.httpMethod = "POST"
        request.setValue("Bearer \(native.credential)", forHTTPHeaderField: "Authorization")
        request.setValue(native.tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
        request.httpBody = try JSONEncoder().encode(send)
        let session = Self.cookieFreeEphemeralSession()
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try JSONDecoder().decode(RemoteMessageSendResult.self, from: data).isAccepted)
        #expect(received == send)
    }

    @Test func sessionStartAttachmentsTraverseNativeLoopbackAndPreserveBytes() async throws {
        var received: RemoteSessionStartRequest?
        let conversationID = RemoteConversationID()
        let harness = try await Self.startHarness(sessionStartHandler: { request, _ in
            received = request
            return .started(conversationID: conversationID)
        })
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let start = RemoteSessionStartRequest(
            clientRequestID: "large-wire-start", workspaceID: UUID(), profileID: "claude", text: "",
            attachments: [.init(filename: "large.txt", data: Data(repeating: 65, count: 200_000))]
        )
        var request = URLRequest(url: harness.baseURL.appending(path: RemoteSessionStartPolicy.startWithAttachmentsPath))
        request.httpMethod = "POST"
        request.setValue("Bearer \(native.credential)", forHTTPHeaderField: "Authorization")
        request.setValue(native.tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
        request.httpBody = try start.encodedForTransport()
        let session = Self.cookieFreeEphemeralSession()
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try JSONDecoder().decode(RemoteSessionStartResponse.self, from: data).result == .started(conversationID: conversationID))
        #expect(received == start)
        #expect(harness.server.attachmentUploadCountForTesting == 0)
    }

    /// Both create routes cross the real listener: the plain one as a
    /// deferred create, the upload one through header admission, which it
    /// releases once the body is decoded.
    @Test func taskCreateTraversesNativeLoopbackWithAndWithoutAttachments() async throws {
        var received: [RemoteTaskCreateRequest] = []
        let taskID = UUID()
        let harness = try await Self.startHarness(taskCreateHandler: { request, _ in
            received.append(request)
            return .created(taskID: taskID)
        })
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let session = Self.cookieFreeEphemeralSession()
        defer { session.invalidateAndCancel() }
        func post(_ path: String, _ create: RemoteTaskCreateRequest) async throws -> RemoteTaskCreateResult {
            var request = URLRequest(url: harness.baseURL.appending(path: path))
            request.httpMethod = "POST"
            request.setValue("Bearer \(native.credential)", forHTTPHeaderField: "Authorization")
            request.setValue(native.tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
            request.httpBody = try create.encodedForTransport()
            let (data, response) = try await session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            return try ConversationEventCoding.makeDecoder().decode(RemoteTaskCreateResponse.self, from: data).result
        }
        let plain = RemoteTaskCreateRequest(
            clientRequestID: "wire-task", workspaceID: UUID(), profileID: "codex", text: "Fix the composer"
        )
        #expect(try await post(RemoteTaskCreatePolicy.createPath, plain) == .created(taskID: taskID))
        let withFile = RemoteTaskCreateRequest(
            clientRequestID: "wire-task-file", workspaceID: UUID(), profileID: "codex", text: "See the notes",
            attachments: [.init(filename: "large.txt", data: Data(repeating: 65, count: 200_000))]
        )
        #expect(try await post(RemoteTaskCreatePolicy.createWithAttachmentsPath, withFile) == .created(taskID: taskID))
        #expect(received == [plain, withFile])
        #expect(harness.server.attachmentUploadCountForTesting == 0)
    }

    @Test func decodedSessionStartReleasesUploadAdmissionWhileItsLauncherWaits() async throws {
        var resumeLaunch: CheckedContinuation<Void, Never>?
        var launchEntered = false
        var deliveredMessage = false
        let conversationID = RemoteConversationID()
        let harness = try await Self.startHarness(
            attachmentUploadTimeoutNanoseconds: 200_000_000,
            attachmentSendHandler: { request, _ in
                deliveredMessage = true
                return .accepted(epoch: request.expectedInputEpoch)
            },
            sessionStartHandler: { _, _ in
                launchEntered = true
                await withCheckedContinuation { resumeLaunch = $0 }
                return .started(conversationID: conversationID)
            }
        )
        defer {
            resumeLaunch?.resume()
            harness.server.stop()
        }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let session = Self.cookieFreeEphemeralSession()
        defer { session.invalidateAndCancel() }
        func upload(path: String, body: Data) -> URLRequest {
            var request = URLRequest(url: harness.baseURL.appending(path: path))
            request.httpMethod = "POST"
            request.setValue("Bearer \(native.credential)", forHTTPHeaderField: "Authorization")
            request.setValue(native.tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
            request.httpBody = body
            return request
        }
        let file = RemoteMessageAttachment(filename: "note.txt", data: Data("Read me".utf8))
        let start = RemoteSessionStartRequest(
            clientRequestID: "pending-start", workspaceID: UUID(), profileID: "claude", text: "Read this",
            attachments: [file]
        )
        let startRequest = upload(path: RemoteSessionStartPolicy.startWithAttachmentsPath, body: try start.encodedForTransport())
        let pending = Task { try await session.data(for: startRequest) }
        defer { pending.cancel() }
        for _ in 0..<100 where !launchEntered {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(launchEntered)
        #expect(harness.server.attachmentUploadCountForTesting == 0)
        let send = RemoteMessageSendRequest(
            conversationID: RemoteConversationID(), clientRequestID: "while-launching",
            expectedInputEpoch: .init(bindingID: UUID(), counter: 1), text: "Read this too", attachments: [file]
        )
        let (sendData, sendResponse) = try await session.data(for: upload(
            path: RemoteAttachmentPolicy.sendPath, body: try JSONEncoder().encode(send)
        ))
        #expect((sendResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(try JSONDecoder().decode(RemoteMessageSendResult.self, from: sendData).isAccepted)
        #expect(deliveredMessage)
        // The upload deadline must not cancel a launch after decoding.
        try await Task.sleep(for: .milliseconds(250))
        let continuation = try #require(resumeLaunch)
        resumeLaunch = nil
        continuation.resume()
        let (startData, startResponse) = try await pending.value
        #expect((startResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(try JSONDecoder().decode(RemoteSessionStartResponse.self, from: startData).result == .started(conversationID: conversationID))
    }

    @Test func attachmentHeadersRejectUnauthenticatedUploadWithoutWaitingForBodyAndLimitAdmission() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        func connection() -> NWConnection {
            let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: harness.port)!, using: .tcp)
            connection.start(queue: DispatchQueue(label: "attachment-header-test"))
            return connection
        }
        func head(authenticated: Bool, path: String = RemoteSessionStartPolicy.startWithAttachmentsPath) -> Data {
            let auth = authenticated ? "Authorization: Bearer \(native.credential)\r\nTailscale-User-Login: \(native.tailscaleLogin)\r\n" : ""
            return Data("POST \(path) HTTP/1.1\r\nHost: localhost\r\n\(auth)Content-Length: \(RemoteAttachmentPolicy.maximumEncodedBodyBytes)\r\n\r\n".utf8)
        }
        let unauthenticated = connection()
        defer { unauthenticated.cancel() }
        unauthenticated.send(content: head(authenticated: false), completion: .contentProcessed { _ in })
        let denied: Data = await withCheckedContinuation { continuation in
            unauthenticated.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                continuation.resume(returning: data ?? Data())
            }
        }
        #expect(String(decoding: denied, as: UTF8.self).hasPrefix("HTTP/1.1 401"))
        #expect(harness.server.attachmentUploadCountForTesting == 0)

        let first = connection()
        defer { first.cancel() }
        first.send(content: head(authenticated: true, path: RemoteAttachmentPolicy.sendPath), completion: .contentProcessed { _ in })
        for _ in 0..<100 where harness.server.attachmentUploadCountForTesting == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.server.attachmentUploadCountForTesting == 1)
        let second = connection()
        defer { second.cancel() }
        second.send(content: head(authenticated: true), completion: .contentProcessed { _ in })
        let busy: Data = await withCheckedContinuation { continuation in
            second.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                continuation.resume(returning: data ?? Data())
            }
        }
        #expect(String(decoding: busy, as: UTF8.self).hasPrefix("HTTP/1.1 503"))
        first.cancel()
        for _ in 0..<100 where harness.server.attachmentUploadCountForTesting != 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.server.attachmentUploadCountForTesting == 0)
    }

    @Test(arguments: [
        RemoteAttachmentPolicy.sendPath,
        RemoteSessionStartPolicy.startWithAttachmentsPath,
        RemoteTaskCreatePolicy.createWithAttachmentsPath,
    ])
    func admittedAttachmentUploadUsesItsAbsoluteDeadlineAndReleasesSlotAfterTimeout(path: String) async throws {
        let harness = try await Self.startHarness(requestHeaderTimeoutNanoseconds: 100_000_000,
                                            attachmentUploadTimeoutNanoseconds: 500_000_000)
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let head = Data(("POST \(path) HTTP/1.1\r\nHost: localhost\r\n"
            + "Authorization: Bearer \(native.credential)\r\nTailscale-User-Login: \(native.tailscaleLogin)\r\n"
            + "Content-Length: 100000\r\n\r\n").utf8)
        func startUpload() -> NWConnection {
            let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: harness.port)!, using: .tcp)
            connection.start(queue: DispatchQueue(label: "attachment-timeout-test"))
            connection.send(content: head, completion: .contentProcessed { _ in })
            return connection
        }
        let first = startUpload()
        defer { first.cancel() }
        for _ in 0..<50 where harness.server.attachmentUploadCountForTesting == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.server.attachmentUploadCountForTesting == 1)
        try await Task.sleep(for: .milliseconds(150))
        #expect(harness.server.attachmentUploadCountForTesting == 1, "Admission replaced the shorter header deadline")
        for _ in 0..<100 where harness.server.attachmentUploadCountForTesting != 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.server.attachmentUploadCountForTesting == 0)
        let next = startUpload()
        defer { next.cancel() }
        for _ in 0..<50 where harness.server.attachmentUploadCountForTesting == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.server.attachmentUploadCountForTesting == 1, "A timed-out upload must release admission")
    }

    @Test func incompletePreAuthRequestIsDroppedAtDeadline() async throws {
        let harness = try await Self.startHarness(requestHeaderTimeoutNanoseconds: 100_000_000)
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)

        let connection = NWConnection(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: harness.port)!,
            using: .tcp
        )
        connection.start(queue: DispatchQueue(label: "remote-access-timeout-test"))
        connection.send(content: Data("GET /api/sessions HTTP/1.1\r\n".utf8), completion: .contentProcessed { _ in })
        defer { connection.cancel() }

        for _ in 0..<40 where harness.server.connectionCountForTesting == 0 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(harness.server.connectionCountForTesting == 1)

        for _ in 0..<40 where harness.server.connectionCountForTesting != 0 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(harness.server.connectionCountForTesting == 0)
    }

    @Test func preAuthConnectionCountIsCapped() async throws {
        let harness = try await Self.startHarness(maximumConnections: 1, requestHeaderTimeoutNanoseconds: 2_000_000_000)
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)

        let queue = DispatchQueue(label: "remote-access-cap-test")
        let connections = (0..<3).map { _ in
            NWConnection(
                host: .ipv4(.loopback),
                port: NWEndpoint.Port(rawValue: harness.port)!,
                using: .tcp
            )
        }
        for connection in connections {
            connection.start(queue: queue)
            connection.send(content: Data("GET / HTTP/1.1\r\n".utf8), completion: .contentProcessed { _ in })
        }
        defer { connections.forEach { $0.cancel() } }

        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(harness.server.connectionCountForTesting == 1)
    }

    @Test func stopClosesTheListener() async throws {
        let harness = try await Self.startHarness()
        try await Self.awaitListening(harness)
        await harness.server.stopAndWaitForListenerCancellation()

        var request = URLRequest(url: harness.baseURL.appending(path: "/"))
        request.timeoutInterval = 1
        do {
            _ = try await URLSession.shared.data(for: request)
            Issue.record("Expected connection failure after stop")
        } catch {
            // Expected: connection refused / cannot connect.
        }
    }

    @Test func stopAndRestartKeepsExistingCredentialValid() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let cookie = try await Self.pairDevice(harness)

        await harness.server.stopAndWaitForListenerCancellation()
        try harness.server.start(port: harness.port)
        try await Self.awaitListening(harness)

        var sessions = URLRequest(url: harness.baseURL.appending(path: "/api/sessions"))
        sessions.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (_, response) = try await URLSession.shared.data(for: sessions)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    private static func makeWebSocket(_ harness: Harness, cookie: String) -> URLSessionWebSocketTask {
        URLSession.shared.webSocketTask(with: webSocketRequest(harness, cookie: cookie))
    }

    private static func webSocketRequest(_ harness: Harness, cookie: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(harness.port)/api/subscribe")!)
        request.setValue(harness.origin, forHTTPHeaderField: "Origin")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        return request
    }

    private static func makeNativeWebSocket(
        _ harness: Harness,
        credential: String,
        tailscaleLogin: String
    ) -> URLSessionWebSocketTask {
        URLSession.shared.webSocketTask(with: nativeWebSocketRequest(
            harness, credential: credential, tailscaleLogin: tailscaleLogin
        ))
    }

    private static func nativeWebSocketRequest(
        _ harness: Harness,
        credential: String,
        tailscaleLogin: String
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(harness.port)/api/subscribe")!)
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue(tailscaleLogin, forHTTPHeaderField: "Tailscale-User-Login")
        return request
    }
}

// MARK: - Live text

extension RemoteAccessGatewayServerTests {
    private static let liveConversationID = RemoteConversationID(
        rawValue: UUID(uuidString: "5C1D5C1D-0000-4000-8000-00000000A11E")!
    )

    private static func liveText(_ text: String, serial: Int = 1, rowEventIDs: [String] = []) -> RemoteConversationLiveText {
        RemoteConversationLiveText(
            conversationID: liveConversationID,
            text: .init(id: .init(session: "process-1", serial: serial), text: text, rowEventIDs: rowEventIDs)
        )
    }

    private static let liveProjectionRunID = RemoteProjectionRunID(
        rawValue: UUID(uuidString: "5C1D5C1D-0000-4000-8000-00000000B22F")!
    )

    private static func eventsPage(eventID: String) -> ConversationEventPage {
        ConversationEventPage(
            conversationID: liveConversationID,
            projectionRunID: liveProjectionRunID,
            projectionGeneration: 1,
            events: [ConversationEvent(
                conversationID: liveConversationID,
                sequence: 1,
                eventID: eventID,
                timestamp: Date(timeIntervalSince1970: 1_786_000_000),
                provider: .claude,
                payload: .assistantMessage(.init(text: "The sky is blue.", phase: .final))
            )],
            latestSequence: 1,
            firstAvailableSequence: 1,
            historyTruncated: false
        )
    }

    private static func streamMessage(from socket: GatewayWebSocket) async throws -> RemoteGatewayStreamMessage {
        let text = try await receiveGatewayText(socket)
        return try ConversationEventCoding.makeDecoder().decode(RemoteGatewayStreamMessage.self, from: Data(text.utf8))
    }

    private static func awaitWebSockets(_ harness: Harness, total: Int) async throws {
        for _ in 0..<80 where harness.server.webSocketClientCount < total {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(harness.server.webSocketClientCount == total)
    }

    /// The live text of a conversation goes to the iPhone app's sockets
    /// only. The web client has no use for it.
    @Test func liveTextGoesToNativeClientsAndNotToTheWebClient() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        #expect(harness.server.broadcastLiveText(Self.liveText("Nobody listens")) == 0)

        let cookie = try await Self.pairDevice(harness)
        let browser = try await Self.connectGatewayWebSocket(Self.webSocketRequest(harness, cookie: cookie))
        defer { Self.closeGatewayWebSocket(browser) }
        try await Self.awaitWebSockets(harness, total: 1)
        // A browser alone gets nothing, and nothing is made for it.
        #expect(harness.server.broadcastLiveText(Self.liveText("Only a browser")) == 0)

        let native = try await Self.pairNativeDevice(harness)
        let phone = try await Self.connectGatewayWebSocket(Self.nativeWebSocketRequest(
            harness, credential: native.credential, tailscaleLogin: native.tailscaleLogin
        ))
        defer { Self.closeGatewayWebSocket(phone) }
        try await Self.awaitWebSockets(harness, total: 2)

        let bytes = harness.server.broadcastLiveText(Self.liveText("The sky"))
        #expect(bytes > 0)
        harness.server.broadcast(.sessionList(Self.makeSnapshot()))

        guard case .conversationLiveText(let received) = try await Self.streamMessage(from: phone) else {
            Issue.record("Expected the live text on the phone's socket")
            return
        }
        #expect(received == Self.liveText("The sky"))
        // The browser's next message is the session list.
        guard case .sessionList = try await Self.streamMessage(from: browser) else {
            Issue.record("Expected the session list as the browser's first message")
            return
        }
    }

    /// Latest wins: while one live frame is on its way, only the newest of
    /// the frames after it waits. The frame that names a text's row goes
    /// out before the events frame that has the row.
    @Test func aNewerLiveTextTakesTheWaitingOnesPlaceAndGoesBeforeItsRow() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let phone = try await Self.connectGatewayWebSocket(Self.nativeWebSocketRequest(
            harness, credential: native.credential, tailscaleLogin: native.tailscaleLogin
        ))
        defer { Self.closeGatewayWebSocket(phone) }
        try await Self.awaitWebSockets(harness, total: 1)

        // One pass of the main thread: no send can complete in between.
        for piece in 1...50 {
            harness.server.broadcastLiveText(Self.liveText(String(repeating: "word ", count: piece)))
        }
        let rowEventID = "claude:answer-1"
        harness.server.broadcastLiveText(Self.liveText("The sky is blue.", rowEventIDs: [rowEventID]))
        harness.server.broadcast(.conversationEvents(Self.eventsPage(eventID: rowEventID)))

        var received: [RemoteGatewayStreamMessage] = []
        while received.count < 3 {
            let message = try await Self.streamMessage(from: phone)
            received.append(message)
            if case .conversationEvents = message { break }
        }
        // The first frame, the newest frame, the row. The 49 between them
        // were never written.
        #expect(received == [
            .conversationLiveText(Self.liveText("word ")),
            .conversationLiveText(Self.liveText("The sky is blue.", rowEventIDs: [rowEventID])),
            .conversationEvents(Self.eventsPage(eventID: rowEventID)),
        ])
    }

    /// A waiting live frame that names no row of an events page stays
    /// behind that page: the page waits for one live frame at most.
    @Test func aWaitingLiveTextThatNamesNoRowOfThePageStaysBehindThePage() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)
        let phone = try await Self.connectGatewayWebSocket(Self.nativeWebSocketRequest(
            harness, credential: native.credential, tailscaleLogin: native.tailscaleLogin
        ))
        defer { Self.closeGatewayWebSocket(phone) }
        try await Self.awaitWebSockets(harness, total: 1)

        // One pass of the main thread: the first frame is on its way, the
        // second waits.
        harness.server.broadcastLiveText(Self.liveText("I will"))
        harness.server.broadcastLiveText(Self.liveText("I will list the files."))
        harness.server.broadcast(.conversationEvents(Self.eventsPage(eventID: "claude:tool-started-1")))
        // The same with a waiting frame that names a row of another page.
        harness.server.broadcastLiveText(Self.liveText("I will list the files.", rowEventIDs: ["claude:note-1"]))
        harness.server.broadcast(.conversationEvents(Self.eventsPage(eventID: "claude:tool-started-2")))

        var received: [RemoteGatewayStreamMessage] = []
        while received.count < 4 {
            received.append(try await Self.streamMessage(from: phone))
        }
        #expect(received == [
            .conversationLiveText(Self.liveText("I will")),
            .conversationEvents(Self.eventsPage(eventID: "claude:tool-started-1")),
            .conversationEvents(Self.eventsPage(eventID: "claude:tool-started-2")),
            .conversationLiveText(Self.liveText("I will list the files.", rowEventIDs: ["claude:note-1"])),
        ])
    }

    /// A phone that reads nothing for a time keeps its connection however
    /// much live text the Mac makes: live frames are no part of the count
    /// that drops a slow client. It then gets the newest text and its
    /// events.
    @Test func aPhoneThatDoesNotReadIsNotDroppedForLiveText() async throws {
        let harness = try await Self.startHarness()
        defer { harness.server.stop() }
        try await Self.awaitListening(harness)
        let native = try await Self.pairNativeDevice(harness)

        // A socket of the test's own, so that nothing reads the frames
        // until the test does.
        let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: harness.port)!, using: .tcp)
        connection.start(queue: DispatchQueue(label: "live-text-slow-phone"))
        defer { connection.cancel() }
        let upgrade = "GET /api/subscribe HTTP/1.1\r\nHost: 127.0.0.1:\(harness.port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
            + "Authorization: Bearer \(native.credential)\r\nTailscale-User-Login: \(native.tailscaleLogin)\r\n\r\n"
        connection.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in })
        try await Self.awaitWebSockets(harness, total: 1)
        #expect(harness.server.nativeWebSocketClientCount == 1)

        // 300 frames of about 40 KB: more than the socket's buffers hold,
        // and more than the 32 unfinished sends that drop a client.
        let body = String(repeating: "A long answer has many words. ", count: 1_300)
        var frames = 0
        for piece in 1...300 {
            harness.server.broadcastLiveText(Self.liveText(body + "\(piece)"))
            frames += 1
            if piece % 10 == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        let rowEventID = "claude:long-answer"
        harness.server.broadcastLiveText(Self.liveText(body + "end", rowEventIDs: [rowEventID]))
        harness.server.broadcast(.conversationEvents(Self.eventsPage(eventID: rowEventID)))
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.server.nativeWebSocketClientCount == 1)

        // The phone reads again.
        let reader = RawWebSocketReader(connection: connection)
        var liveTexts: [RemoteConversationLiveText] = []
        var sawRow = false
        while sawRow == false {
            let text = try await reader.nextTextFrame()
            switch try ConversationEventCoding.makeDecoder().decode(RemoteGatewayStreamMessage.self, from: Data(text.utf8)) {
            case .conversationLiveText(let liveText): liveTexts.append(liveText)
            case .conversationEvents: sawRow = true
            default: break
            }
        }
        // It did not get every frame, the newest came last, and the frame
        // that names the row came before the row.
        #expect(liveTexts.count < frames, "\(liveTexts.count) of \(frames) frames were written")
        #expect(liveTexts.last == Self.liveText(body + "end", rowEventIDs: [rowEventID]))
        #expect(harness.server.nativeWebSocketClientCount == 1)
    }
}

/// Reads a server's WebSocket text frames from a plain TCP connection, after
/// the upgrade's answer. A server's frames are not masked.
private actor RawWebSocketReader {
    private let connection: NWConnection
    private var buffer = Data()
    private var sawUpgrade = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    func nextTextFrame() async throws -> String {
        if sawUpgrade == false {
            let end = Data("\r\n\r\n".utf8)
            while buffer.range(of: end) == nil { try await fill() }
            buffer.removeSubrange(buffer.startIndex ..< buffer.range(of: end)!.upperBound)
            sawUpgrade = true
        }
        while true {
            try await need(2)
            let opcode = buffer[buffer.startIndex] & 0x0F
            var length = Int(buffer[buffer.startIndex + 1] & 0x7F)
            var header = 2
            if length == 126 {
                try await need(4)
                length = Int(buffer[buffer.startIndex + 2]) << 8 | Int(buffer[buffer.startIndex + 3])
                header = 4
            } else if length == 127 {
                try await need(10)
                length = buffer[(buffer.startIndex + 2) ..< (buffer.startIndex + 10)].reduce(0) { $0 << 8 | Int($1) }
                header = 10
            }
            try await need(header + length)
            let payload = buffer[(buffer.startIndex + header) ..< (buffer.startIndex + header + length)]
            buffer.removeSubrange(buffer.startIndex ..< (buffer.startIndex + header + length))
            if opcode == 0x1 { return String(decoding: payload, as: UTF8.self) }
        }
    }

    private func need(_ count: Int) async throws {
        while buffer.count < count { try await fill() }
    }

    private func fill() async throws {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let data, data.isEmpty == false {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? NWError.posix(isComplete ? .ECONNRESET : .EIO))
                }
            }
        }
        buffer.append(data)
    }
}
