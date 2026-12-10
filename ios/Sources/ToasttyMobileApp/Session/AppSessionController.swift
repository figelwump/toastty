import Foundation
import Observation
import RemoteProtocol
import ToasttyMobileDomain

protocol AppSessionCredentialVault: GatewayCredentialProvider, Sendable {
    func restore() async -> MobileCredentialLoadResult
    func install(_ credential: StoredMobileCredential) async throws -> MobileCredentialGeneration
    func currentCredential() async -> StoredMobileCredential?
    func currentGeneration() async -> MobileCredentialGeneration
    func delete() async throws
    func delete(ifCurrent generation: MobileCredentialGeneration) async throws -> Bool
}

extension MobileCredentialVault: AppSessionCredentialVault {}

struct CoordinatorPreviewSnapshot: Equatable {
    let conversationID: UUID?
    let runID: RemoteProjectionRunID
    let generation: UInt64?
}

@MainActor
protocol AppLiveSessionsControlling: AnyObject {
    var coordinatorPreviewSnapshot: CoordinatorPreviewSnapshot? { get }
    func setCoveredBySavedPage(_ covered: Bool)
    func installCoordinatorPreview(_ cache: CoordinatorPreviewCache)
    var projectionRunID: String? { get }
    var projectionGeneration: UInt64? { get }
    var activeConversationCursor: UInt64? { get }
    var activeConversationController: LiveConversationController? { get }
    func recentTranscript(for conversationID: UUID) -> LiveSessionsController.RecentTranscript?
    func discardRecentTranscripts()
    var supportsPushNotifications: Bool { get }
    var connectionGeneration: UInt64 { get }
    func composerPresentation(for conversation: MobileConversation) -> ToasttyComposerPresentation?
    func installDiagnosticEventHandler(_ handler: @escaping @MainActor (ToasttyConnectionDiagnosticEvent) -> Void)
    func start() async
    func foreground(lifecycleSequence: UInt64, backgroundedAt: ContinuousClock.Instant?) async
    func refresh() async
    /// Returns the remaining grace while the stream stays open, or nil once it
    /// was suspended instead.
    func background(lifecycleSequence: UInt64) async -> Duration?
    func updateDeviceScopes(_ scopes: [RemoteDeviceScope]) async
    func stopObserving()
    /// The app became active, or stopped being active.
    func sceneActivityChanged(isActive: Bool)
}

extension LiveSessionsController: AppLiveSessionsControlling {
    func installDiagnosticEventHandler(_ handler: @escaping @MainActor (ToasttyConnectionDiagnosticEvent) -> Void) {
        onDiagnosticEvent = handler
    }
}

extension AppLiveSessionsControlling {
    var coordinatorPreviewSnapshot: CoordinatorPreviewSnapshot? { nil }
    func setCoveredBySavedPage(_ covered: Bool) {}
    func installCoordinatorPreview(_ cache: CoordinatorPreviewCache) {}
    func installDiagnosticEventHandler(_ handler: @escaping @MainActor (ToasttyConnectionDiagnosticEvent) -> Void) {}
    var activeConversationController: LiveConversationController? { nil }
    func recentTranscript(for conversationID: UUID) -> LiveSessionsController.RecentTranscript? { nil }
    func discardRecentTranscripts() {}
    var supportsPushNotifications: Bool { false }
    var connectionGeneration: UInt64 { 0 }
    func composerPresentation(for conversation: MobileConversation) -> ToasttyComposerPresentation? { nil }
    func sceneActivityChanged(isActive: Bool) {}
}

typealias AppLiveSessionsFactory = @MainActor (
    StoredMobileCredential,
    any GatewayCredentialProvider,
    HomeScreenController,
    @escaping @MainActor (LiveConnectionTerminal) -> Void,
    @escaping @MainActor (LiveProjectionFreshness) -> Void
) -> any AppLiveSessionsControlling

@MainActor
@Observable
final class AppSessionController {
    private(set) var state: AppSessionState
    private(set) var pairedDevice: PairedDevicePresentation?
    private(set) var pairingController: PairingController?
    private(set) var liveController: (any AppLiveSessionsControlling)?
    let homeController: HomeScreenController
    let coordinatorPreview: CoordinatorPreviewCache
    let pushController: ToasttyPushController?

    private let runtimeMode: ToasttyMobileRuntimeMode
    private let usesFixtureHarness: Bool
    private let credentialVault: any AppSessionCredentialVault
    private let pairingClient: any NativePairingClientProtocol
    private let scanner: any PairingCodeScanning
    private let deviceName: @MainActor @Sendable () -> String
    private let liveSessionsFactory: AppLiveSessionsFactory
    private let initialConnectTimeout: Duration
    private let backgroundExecution: (any BackgroundExecutionHolding)?
    private let backgroundHoldCeiling: Duration
    private var onDiagnosticEvent: @MainActor (ToasttyConnectionDiagnosticEvent) -> Void
    private var hasRestored = false
    private var liveSessionID: UUID?
    private var deviceRefreshRequestID: UUID?
    private var initialConnectTimeoutTask: Task<Void, Never>?
    private var sceneLifecycleSequence: UInt64 = 0
    private var isSceneBackgrounded = false
    private var sceneBackgroundedAt: ContinuousClock.Instant?
    private var backgroundHold: BackgroundExecutionHoldID?
    private var backgroundHoldGeneration: UInt64 = 0
    private var backgroundHoldReleaseTask: Task<Void, Never>?

    var credentialProvider: any GatewayCredentialProvider { credentialVault }

    /// Unknown data must not clear the badge retained by iOS. Count only a
    /// complete live projection, or explicitly clear when pairing is unusable.
    /// While the Mac runs the task system, the badge shows the yellow number
    /// on Home's Needs you switcher: the sessions, task spaces and tasks that
    /// need the user, without those that only wait for a review.
    var appIconBadgeCount: Int? {
        switch state {
        case .paired(.live):
            homeController.freshness == .live
                ? MobileHomeBuckets.needsYouCounts(in: homeController.snapshot)?.needsYou
                    ?? homeController.sessionsNeedingAttention().count
                : nil
        case .restoring, .keychainLocked, .repairNeeded(.unavailable),
             .paired(.connecting), .paired(.reconnecting), .paired(.unreachable):
            nil
        case .unpaired, .pairing, .repairNeeded(.corrupt), .incompatible,
             .paired(.authorizationDenied):
            0
        }
    }

    var previewService: ToasttyPreviewService {
        if usesFixtureHarness { return .fixture }
        guard let pairedDevice else { return ToasttyPreviewService() }
        let vault = credentialVault
        let provider = ToasttyPreviewCredentialProvider(vault: vault,
            gatewayURL: pairedDevice.gatewayURL, deviceID: pairedDevice.device.id)
        let client = GatewayClient(baseURL: pairedDevice.gatewayURL, credentialProvider: provider)
        return ToasttyPreviewService(content: { target in
            let generation = await vault.currentGeneration()
            let content = try await client.preview(target)
            guard await vault.currentGeneration() == generation else { throw RemotePreviewError.stale }
            return content
        }, resource: { request in
            let generation = await vault.currentGeneration()
            let resource = try await client.previewResource(request)
            guard await vault.currentGeneration() == generation else { throw RemotePreviewError.stale }
            return resource
        }, attachmentImage: { request in
            let generation = await vault.currentGeneration()
            let image = try await client.coordinatorAttachmentImage(request)
            guard await vault.currentGeneration() == generation, let data = image.data else {
                throw RemotePreviewError.stale
            }
            return data
        })
    }

    var currentDeviceSummary: RemoteGatewayDeviceSummary? {
        pairedDevice?.device
    }

    init(
        runtimeMode: ToasttyMobileRuntimeMode,
        usesFixtureHarness: Bool = false,
        credentialVault: any AppSessionCredentialVault,
        pairingClient: any NativePairingClientProtocol,
        scanner: any PairingCodeScanning,
        deviceName: @escaping @MainActor @Sendable () -> String,
        initialState: AppSessionState = .restoring,
        initialPairedDevice: PairedDevicePresentation? = nil,
        initialSnapshot: MobileHomeSnapshot,
        initialConnectionState: MobileConnectionState,
        pushController: ToasttyPushController? = nil,
        coordinatorPreview: CoordinatorPreviewCache = CoordinatorPreviewCache(),
        initialConnectTimeout: Duration = .seconds(10),
        backgroundExecution: (any BackgroundExecutionHolding)? = nil,
        backgroundHoldCeiling: Duration = ConnectionCoordinator.defaultBackgroundGracePeriod,
        onDiagnosticEvent: @escaping @MainActor (ToasttyConnectionDiagnosticEvent) -> Void = { _ in },
        liveSessionsFactory: @escaping AppLiveSessionsFactory = AppSessionController.makeLiveSessionsController
    ) {
        self.runtimeMode = runtimeMode
        self.usesFixtureHarness = usesFixtureHarness
        self.credentialVault = credentialVault
        self.coordinatorPreview = coordinatorPreview
        self.pairingClient = pairingClient
        self.scanner = scanner
        self.deviceName = deviceName
        self.liveSessionsFactory = liveSessionsFactory
        self.initialConnectTimeout = initialConnectTimeout
        self.backgroundExecution = backgroundExecution
        self.backgroundHoldCeiling = backgroundHoldCeiling
        self.onDiagnosticEvent = onDiagnosticEvent
        self.pushController = pushController
        pushController?.installDiagnosticEventHandler(onDiagnosticEvent)
        state = initialState
        pairedDevice = initialPairedDevice
        homeController = HomeScreenController(
            runtimeMode: runtimeMode,
            snapshot: initialSnapshot,
            connectionState: initialConnectionState
        )
    }

    func restoreIfNeeded() async {
        guard !hasRestored else { return }
        hasRestored = true
        await pushController?.restore()

        if usesFixtureHarness, state != .restoring {
            // Fixture screens already have their presentation, but guarded
            // device actions still need the fixture's stored credential.
            _ = await credentialVault.restore()
            return
        }

        switch await credentialVault.restore() {
        case .missing:
            coordinatorPreview.beginInvalidatingPairing()
            transitionToUnpaired()
        case .available(let credential):
            coordinatorPreview.restore(credential: credential)
            prepareProjection(for: credential)
            pairedDevice = PairedDevicePresentation(credential: credential)
            state = .paired(initialPairedPresentation)
            await configureAndStartLive(for: credential)
        case .locked:
            state = .keychainLocked
        case .corrupt:
            state = .repairNeeded(.corrupt)
        case .incompatible(let storedVersion):
            state = .incompatible(.credentialSchema(storedVersion: storedVersion))
        case .failed:
            state = .repairNeeded(.unavailable)
        }
    }

    func retryRestoration() async {
        state = .restoring
        hasRestored = false
        await restoreIfNeeded()
    }

    /// A corrupt local record cannot authenticate a revocation request. Remove
    /// only the generation the user confirmed, then begin a fresh pairing.
    func forgetCorruptPairing() async {
        guard state == .repairNeeded(.corrupt) else { return }
        state = .restoring
        let generation = await credentialVault.currentGeneration()
        guard await credentialVault.currentCredential() == nil else {
            await retryRestoration()
            return
        }
        do {
            guard await coordinatorPreview.invalidatePairing() else {
                state = .repairNeeded(.unavailable)
                return
            }
            if try await credentialVault.delete(ifCurrent: generation) {
                transitionToUnpaired()
                beginPairing()
            } else {
                await retryRestoration()
            }
        } catch {
            state = .repairNeeded(.unavailable)
        }
    }

    func beginPairing() {
        coordinatorPreview.beginInvalidatingPairing()
        let controller = PairingController(
            client: pairingClient,
            credentialVault: credentialVault,
            scanner: scanner,
            deviceName: deviceName,
            onPaired: { [weak self] credential in
                guard let self else { return }
                self.coordinatorPreview.install(credential: credential)
                self.prepareProjection(for: credential)
                self.pairedDevice = PairedDevicePresentation(credential: credential)
                self.pairingController = nil
                self.state = .paired(self.initialPairedPresentation)
                Task { @MainActor [weak self] in
                    await self?.configureAndStartLive(for: credential)
                }
            }
        )
        pairingController = controller
        state = .pairing
    }

    func cancelPairing() {
        guard pairingController?.cancel() != false else { return }
        pairingController = nil
        state = .unpaired
    }

    func applyLiveSnapshot(
        _ snapshot: MobileHomeSnapshot,
        connectionState: MobileConnectionState
    ) {
        guard state.isPaired else { return }
        let freshness: LiveProjectionFreshness = switch connectionState {
        case .live: .live
        case .reconnecting: .reconnecting
        case .offline: .unreachable
        }
        homeController.update(
            snapshot: snapshot,
            connectionState: connectionState,
            freshness: freshness
        )
        switch connectionState {
        case .live:
            state = .paired(.live)
        case .reconnecting:
            state = .paired(.reconnecting)
        case .offline:
            state = .paired(.unreachable)
        }
        updatePushConnection()
    }

    func markReconnecting() {
        guard state.isPaired else { return }
        homeController.connectionState = .reconnecting
        state = .paired(.reconnecting)
        updatePushConnection()
    }

    func markUnreachable() {
        guard state.isPaired else { return }
        homeController.connectionState = .offline
        state = .paired(.unreachable)
        updatePushConnection()
    }

    func markAuthorizationDenied() {
        guard state.isPaired else { return }
        coordinatorPreview.beginInvalidatingPairing()
        state = .paired(.authorizationDenied)
        updatePushConnection()
    }

    /// A 401 is allowed to remove only the credential generation that made
    /// the failed request. A newer successful pairing must survive a stale
    /// callback from older network work.
    func handleUnauthorized(credentialGeneration: MobileCredentialGeneration) async {
        let revokedPairingID = pairedDevice?.device.id
        do {
            if await credentialVault.currentGeneration() == credentialGeneration {
                guard await coordinatorPreview.invalidatePairing() else {
                    state = .repairNeeded(.unavailable)
                    return
                }
                guard await credentialVault.currentGeneration() == credentialGeneration else { return }
                if let pushController, !(await pushController.prepareForUnpair(pairingID: revokedPairingID)) {
                    state = .repairNeeded(.unavailable)
                    updatePushConnection()
                    return
                }
            }
            if try await credentialVault.delete(ifCurrent: credentialGeneration) {
                transitionToUnpaired()
            }
        } catch {
            state = .repairNeeded(.unavailable)
        }
    }

    func currentCredentialGeneration() async -> MobileCredentialGeneration {
        await credentialVault.currentGeneration()
    }

    /// Unpair first asks the Mac to revoke this device. The caller supplies
    /// that best-effort operation so Settings can own its live client without
    /// creating a dependency cycle here. Durable push cleanup must be saved
    /// first, and only the original pairing generation can be removed.
    @discardableResult
    func unpair(expectedGeneration: MobileCredentialGeneration? = nil, expectedPairingID: UUID? = nil,
                revoke: @escaping @Sendable () async -> Void) async -> Bool {
        let pairing = pairedDevice
        let generation = await credentialVault.currentGeneration()
        guard expectedGeneration.map({ $0 == generation }) ?? true,
              expectedPairingID.map({ $0 == pairing?.device.id }) ?? true else { return false }
        if let pairing {
            guard let credential = await credentialVault.currentCredential(),
                  credential.gatewayURL == pairing.gatewayURL, credential.device.id == pairing.device.id,
                  await credentialVault.currentGeneration() == generation else { return false }
        }
        guard await coordinatorPreview.invalidatePairing(),
              await credentialVault.currentGeneration() == generation else { return false }
        if let pushController, !(await pushController.prepareForUnpair(pairingID: pairing?.device.id)) { return false }
        await revoke()
        do {
            guard try await credentialVault.delete(ifCurrent: generation) else { return false }
            transitionToUnpaired()
            return true
        } catch {
            state = .repairNeeded(.unavailable)
            return false
        }
    }

    @discardableResult
    func unpairCurrentDevice() async -> Bool {
        guard let pairedDevice else { return false }
        let generation = await credentialVault.currentGeneration()
        let credentialProvider = ToasttyPushCredentialProvider(vault: credentialVault,
            gatewayURL: pairedDevice.gatewayURL, pairingID: pairedDevice.device.id, generation: generation)
        let shouldRevoke = !usesFixtureHarness
        return await unpair(expectedGeneration: generation, expectedPairingID: pairedDevice.device.id) {
            guard shouldRevoke else { return }
            let client = NativeDeviceClient(
                baseURL: pairedDevice.gatewayURL,
                credentialProvider: credentialProvider
            )
            _ = try? await client.revokeCurrentDevice()
        }
    }

    func installDiagnosticEventHandler(
        _ handler: @escaping @MainActor (ToasttyConnectionDiagnosticEvent) -> Void
    ) {
        onDiagnosticEvent = handler
        liveController?.installDiagnosticEventHandler(handler)
        pushController?.installDiagnosticEventHandler(handler)
    }

    func installDiagnosticRecordHandler(
        _ handler: @escaping @MainActor (ToasttyDiagnosticRecord) -> Void
    ) {
        installDiagnosticEventHandler { handler(ToasttyDiagnosticRecord(event: $0)) }
        pushController?.installDiagnosticRecordHandler(handler)
    }

    func refreshCurrentDevice() async {
        guard !usesFixtureHarness, let pairedDevice else { return }
        let requestID = UUID()
        deviceRefreshRequestID = requestID
        let emit = onDiagnosticEvent
        emit(.gatewayRequestStarted)
        let generation = await credentialVault.currentGeneration()
        let client = NativeDeviceClient(
            baseURL: pairedDevice.gatewayURL,
            credentialProvider: credentialVault
        )
        do {
            let response = try await client.currentDevice()
            let credentialIsCurrent = await credentialVault.currentGeneration() == generation
            guard deviceRefreshRequestID == requestID, credentialIsCurrent else {
                emit(.gatewayRequestSucceeded)
                return
            }
            coordinatorPreview.confirmCurrentDevice(response, gatewayURL: pairedDevice.gatewayURL)
            self.pairedDevice = PairedDevicePresentation(
                gatewayURL: pairedDevice.gatewayURL,
                device: response.device,
                credentialCreatedAt: response.credentialCreatedAt
            )
            await liveController?.updateDeviceScopes(response.device.scopes)
            emit(.gatewayRequestSucceeded)
        } catch let failure as NativeGatewayFailure {
            let credentialIsCurrent = await credentialVault.currentGeneration() == generation
            guard deviceRefreshRequestID == requestID, credentialIsCurrent else {
                emit(.gatewayRequestFailed)
                return
            }
            emit(.gatewayRequestFailed)
            switch failure {
            case .unauthenticated:
                await handleUnauthorized(credentialGeneration: generation)
            case .authorizationDenied:
                markAuthorizationDenied()
            case .protocolMismatch(let version):
                state = .incompatible(.gatewayProtocol(version: version ?? "unknown"))
            case .network, .server, .http, .invalidResponse, .pairingRejected,
                 .rateLimited, .capabilityUnavailable:
                break
            }
        } catch {
            emit(.gatewayRequestFailed)
            // Settings retains the last securely stored device summary when a
            // refresh cannot complete. Connection state owns reachability UI.
        }
    }

    func refreshLiveSessions() async {
        guard !usesFixtureHarness else { return }
        await liveController?.refresh()
    }

    func sceneBecameInactive() {
        pairingController?.sceneBecameInactive()
        liveController?.sceneActivityChanged(isActive: false)
    }

    func sceneEnteredBackground() {
        liveController?.sceneActivityChanged(isActive: false)
        pushController?.enteredBackground()
        isSceneBackgrounded = true
        sceneBackgroundedAt = .now
        sceneLifecycleSequence &+= 1
        let sequence = sceneLifecycleSequence
        let sessionID = liveSessionID
        // Ask for background time before any actor hop: iOS suspends the
        // process about a second after this event and aborts its sockets.
        // The hold is resized once the coordinator reports how long it keeps
        // the stream, and released early when it suspended instead.
        if liveController != nil { beginBackgroundHold() }
        Task {
            await deliverBackground(sequence: sequence, sessionID: sessionID, to: liveController)
        }
    }

    /// Reports the scene background to one live controller and sizes the
    /// current hold from its answer. A reply from a replaced controller or a
    /// superseded scene event leaves the hold to its ceiling or its release.
    private func deliverBackground(
        sequence: UInt64,
        sessionID: UUID?,
        to controller: (any AppLiveSessionsControlling)?
    ) async {
        guard let controller, sequence == sceneLifecycleSequence, sessionID == liveSessionID else { return }
        let retainedFor = await controller.background(lifecycleSequence: sequence)
        guard sequence == sceneLifecycleSequence, sessionID == liveSessionID else { return }
        limitBackgroundHold(to: retainedFor ?? .zero)
    }

    private func beginBackgroundHold() {
        releaseBackgroundHold()
        guard let backgroundExecution else { return }
        backgroundHoldGeneration &+= 1
        let generation = backgroundHoldGeneration
        backgroundHold = backgroundExecution.begin(name: "Toastty connection grace") { [weak self] in
            // A late expiration must not end a newer hold.
            guard let self, backgroundHoldGeneration == generation else { return }
            releaseBackgroundHold()
        }
        // The coordinator's reply can lag behind stream teardown. Until it
        // arrives, the hold lasts at most the grace it could ever report.
        limitBackgroundHold(to: backgroundHoldCeiling)
    }

    private func limitBackgroundHold(to duration: Duration) {
        guard let holdID = backgroundHold else { return }
        guard duration > .zero else {
            releaseBackgroundHold()
            return
        }
        backgroundHoldReleaseTask?.cancel()
        backgroundHoldReleaseTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, backgroundHold == holdID else { return }
            releaseBackgroundHold()
        }
    }

    private func releaseBackgroundHold() {
        backgroundHoldReleaseTask?.cancel()
        backgroundHoldReleaseTask = nil
        guard let holdID = backgroundHold else { return }
        backgroundHold = nil
        backgroundExecution?.end(holdID)
    }

    func sceneBecameActive() {
        liveController?.sceneActivityChanged(isActive: true)
        releaseBackgroundHold()
        pushController?.enteredForeground()
        pairingController?.sceneBecameActive()
        isSceneBackgrounded = false
        let backgroundedAt = sceneBackgroundedAt
        sceneLifecycleSequence &+= 1
        let sequence = sceneLifecycleSequence
        let sessionID = liveSessionID
        Task {
            guard sequence == sceneLifecycleSequence, sessionID == liveSessionID else { return }
            await liveController?.foreground(lifecycleSequence: sequence, backgroundedAt: backgroundedAt)
            guard sequence == sceneLifecycleSequence, sessionID == liveSessionID else { return }
            sceneBackgroundedAt = nil
            await refreshCurrentDevice()
        }
    }

    private func transitionToUnpaired() {
        initialConnectTimeoutTask?.cancel()
        initialConnectTimeoutTask = nil
        releaseBackgroundHold()
        liveController?.stopObserving()
        liveController = nil
        liveSessionID = nil
        pairedDevice = nil
        pairingController = nil
        homeController.dismissConversation()
        homeController.dismissRemovalMessage()
        homeController.update(
            snapshot: MobileHomeSnapshot(hostName: "Toastty Mac", workspaces: []),
            connectionState: .offline,
            freshness: .unreachable
        )
        state = .unpaired
        pushController?.updateConnection(gatewayURL: nil, pairingID: nil, connected: false, supported: false)
    }

    private func configureAndStartLive(for credential: StoredMobileCredential) async {
        guard !usesFixtureHarness else { return }

        let generation = await credentialVault.currentGeneration()
        let sessionID = UUID()
        liveSessionID = sessionID
        let controller = liveSessionsFactory(
            credential,
            credentialVault,
            homeController,
            { [weak self] terminal in
                guard let self, self.liveSessionID == sessionID else { return }
                switch terminal {
                case .requiresAuthentication:
                    Task { await self.handleUnauthorized(credentialGeneration: generation) }
                case .authorizationDenied:
                    self.markAuthorizationDenied()
                case .incompatibleProtocol(let version):
                    self.state = .incompatible(.gatewayProtocol(version: version))
                }
            },
            { [weak self] freshness in
                guard let self, self.liveSessionID == sessionID, self.state.isPaired else { return }
                let isInitialConnect = self.state == .paired(.connecting)
                switch freshness {
                case .live:
                    self.state = .paired(.live)
                case .connecting:
                    // The first attempt is in flight; the loading screen stays
                    // up. Outside initial connect this reads as reconnecting.
                    if !isInitialConnect {
                        self.state = .paired(.reconnecting)
                    }
                case .reconnecting:
                    self.state = .paired(.reconnecting)
                case .stale:
                    // Backgrounding mid-initial-connect suspends the runtime;
                    // keep the loading screen so foregrounding resumes it.
                    if !isInitialConnect {
                        self.state = .paired(.unreachable)
                    }
                case .unreachable:
                    self.state = .paired(.unreachable)
                }
                if freshness == .live { self.coordinatorPreview.macHistoryDidUpdate() }
                self.updatePushConnection()
            }
        )
        // A hold sized by the outgoing controller must not outlive it.
        releaseBackgroundHold()
        liveController?.stopObserving()
        liveController = controller
        controller.installCoordinatorPreview(coordinatorPreview)
        controller.installDiagnosticEventHandler(onDiagnosticEvent)
        await controller.updateDeviceScopes(credential.device.scopes)
        beginInitialConnectTimeout(sessionID: sessionID)
        await controller.start()
        if isSceneBackgrounded, liveSessionID == sessionID {
            beginBackgroundHold()
            await deliverBackground(sequence: sceneLifecycleSequence, sessionID: sessionID, to: controller)
        }
        updatePushConnection()
    }

    private func updatePushConnection() {
        pushController?.updateConnection(gatewayURL: pairedDevice?.gatewayURL,
            pairingID: pairedDevice?.device.id, connected: state == .paired(.live),
            supported: liveController?.supportsPushNotifications == true,
            connectionGeneration: liveController?.connectionGeneration ?? 0)
    }

    /// The fixture harness has no live runtime to advance freshness, so it
    /// must never enter `.connecting` or the loading screen would never
    /// yield to home.
    private var initialPairedPresentation: PairedConnectionPresentation {
        usesFixtureHarness ? .reconnecting : .connecting
    }

    /// The loading screen must never spin forever. Transport failures fall
    /// through promptly via freshness, but a hung first attempt (dead network
    /// before the URL timeout) needs this cap.
    private func beginInitialConnectTimeout(sessionID: UUID) {
        initialConnectTimeoutTask?.cancel()
        initialConnectTimeoutTask = Task { [weak self, initialConnectTimeout] in
            try? await Task.sleep(for: initialConnectTimeout)
            guard !Task.isCancelled,
                  let self,
                  self.liveSessionID == sessionID,
                  self.state == .paired(.connecting) else { return }
            self.state = .paired(.unreachable)
        }
    }

    private func prepareProjection(for credential: StoredMobileCredential) {
        guard !usesFixtureHarness else { return }
        homeController.dismissConversation()
        homeController.dismissRemovalMessage()
        homeController.update(
            snapshot: MobileHomeSnapshot(
                hostName: credential.gatewayURL.host ?? "Toastty Mac",
                workspaces: []
            ),
            connectionState: .reconnecting,
            freshness: .connecting
        )
    }

    static func makeLiveSessionsController(
        credential: StoredMobileCredential,
        credentialProvider: any GatewayCredentialProvider,
        homeController: HomeScreenController,
        onTerminal: @escaping @MainActor (LiveConnectionTerminal) -> Void,
        onFreshness: @escaping @MainActor (LiveProjectionFreshness) -> Void
    ) -> any AppLiveSessionsControlling {
        let coordinator = ConnectionCoordinator(
            gateway: GatewayClient(
                baseURL: credential.gatewayURL,
                credentialProvider: credentialProvider
            ),
            eventStream: EventStreamClient(
                baseURL: credential.gatewayURL,
                credentialProvider: credentialProvider
            ),
            deviceScopes: credential.device.scopes
        )
        return LiveSessionsController(
            coordinator: coordinator,
            hostName: credential.gatewayURL.host ?? "Toastty Mac",
            homeController: homeController,
            onTerminal: onTerminal,
            onFreshness: onFreshness
        )
    }
}

/// A sheet created for one pairing must never send a replacement host's token
/// to the previous host, even if pairing changes while a resource is loading.
private struct ToasttyPreviewCredentialProvider: GatewayCredentialProvider {
    let vault: any AppSessionCredentialVault
    let gatewayURL: URL
    let deviceID: UUID
    func credential() async throws -> GatewayCredential? {
        guard let credential = await vault.currentCredential(),
              credential.gatewayURL == gatewayURL, credential.device.id == deviceID else {
            throw RemotePreviewError.stale
        }
        return .bearer(token: credential.bearerToken)
    }
}
