import AppKit
import CoreState
import Foundation
import Network
import RemoteProtocol
import Testing
@testable import ToasttyApp

@Suite(.serialized)
struct RemoteAccessTailnetSetupLifecycleTests {
    @MainActor
    @Test func portConflictExplainsRecoveryAndNeverRunsServe() async throws {
        for synchronousFailure in [false, true] {
            let fixture = try RemoteAccessTailnetSetupFixture()
            defer { fixture.cleanup() }
            if synchronousFailure { fixture.server.startError = .posix(.EADDRINUSE) }
            fixture.service.setEnabledFromSettings(true, persist: false)
            if !synchronousFailure { fixture.server.reportFailure(.portInUse) }
            await Task.yield()
            let message = try #require(fixture.service.startupError)
            #expect(message.contains("42990"))
            #expect(message.contains("already in use"))
            #expect(message.contains("another Toastty"))
            #expect(await fixture.setup.calls.isEmpty)
            #expect(!fixture.service.canIssueNativePairingOffer)
            #expect(!fixture.service.isEnabled)

            fixture.server.startError = nil
            fixture.service.setEnabledFromSettings(true, persist: false)
            fixture.server.reportReady(port: 42_990)
            _ = try await fixture.setup.waitForCalls(1)
            await fixture.setup.finishCall(0, with: .success("https://retry.example.ts.net"))
            try await fixture.waitForState(.configured)
        }
    }

    @MainActor
    @Test func ordinaryEnableKeepsItsListenerOnlyBehavior() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(origin: "https://manual.example.ts.net")
        defer { fixture.cleanup() }
        fixture.service.setEnabled(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        await Task.yield()
        #expect(await fixture.setup.calls.isEmpty)
        #expect(fixture.service.tailnetSetupState == .unchecked)
        #expect(fixture.service.canIssueNativePairingOffer)
    }

    @MainActor
    @Test func explicitEnablePreparesSetupBeforeSynchronousListenerReadiness() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture()
        defer { fixture.cleanup() }
        fixture.server.readyPortOnStart = 42_992
        fixture.service.setEnabledFromSettings(true, persist: false)
        let calls = try await fixture.setup.waitForCalls(1)
        #expect(calls == [.init(port: 42_992, configuredOrigin: "", configureIfNeeded: true)])
        await fixture.setup.finishCall(0, with: .success("https://sync.example.ts.net"))
        try await fixture.waitForState(.configured)
    }

    @MainActor
    @Test func restoredAccessDoesNotConfigureTailscaleAndSettingsVerificationIsReadOnly() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(initiallyEnabled: true)
        defer { fixture.cleanup() }
        #expect(fixture.service.activationState == .starting)
        fixture.server.reportReady(port: 42_990)
        await Task.yield()
        #expect(await fixture.setup.calls.isEmpty)
        #expect(fixture.service.tailnetSetupState == .unchecked)

        fixture.service.verifyTailnetSetupIfNeeded()
        fixture.service.verifyTailnetSetupIfNeeded()
        let calls = try await fixture.setup.waitForCalls(1)
        #expect(calls == [.init(port: 42_990, configuredOrigin: "", configureIfNeeded: false)])
        await fixture.setup.finishCall(0, with: .success("https://restored.example.ts.net"))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.tailnetOrigin == "https://restored.example.ts.net")
        #expect(fixture.service.canIssueNativePairingOffer)
        fixture.service.verifyTailnetSetupIfNeeded()
        await Task.yield()
        #expect(await fixture.setup.calls.count == 1)
    }

    @MainActor
    @Test func explicitEnableWaitsForListenerAndUsesItsReportedPort() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture()
        defer { fixture.cleanup() }
        fixture.service.setEnabledFromSettings(true, persist: false)
        #expect(fixture.service.tailnetSetupState == .waitingForListener)
        #expect(fixture.service.activationState == .starting)
        await Task.yield()
        #expect(await fixture.setup.calls.isEmpty)
        #expect(fixture.service.canIssueNativePairingOffer == false)

        fixture.server.reportReady(port: 42_991)
        fixture.service.verifyTailnetSetupIfNeeded()
        let calls = try await fixture.setup.waitForCalls(1)
        #expect(calls == [.init(port: 42_991, configuredOrigin: "", configureIfNeeded: true)])
        #expect(fixture.service.tailnetSetupState == .configuring)
        await fixture.setup.finishCall(0, with: .success("https://setup.example.ts.net"))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.activationState == .ready(port: 42_991))
        #expect(fixture.service.tailnetOrigin == "https://setup.example.ts.net")
        fixture.service.issueNativePairingOffer()
        #expect(fixture.service.currentNativePairingOffer?.qrPayload.gatewayURL.absoluteString == "https://setup.example.ts.net")
    }

    @MainActor
    @Test func verificationPreservesTheUserEnteredOrigin() async throws {
        let origin = "https://MANUAL.example.ts.net/"
        let fixture = try RemoteAccessTailnetSetupFixture(initiallyEnabled: true, origin: origin)
        defer { fixture.cleanup() }
        fixture.server.reportReady(port: 42_990)
        fixture.service.verifyTailnetSetupIfNeeded()
        let calls = try await fixture.setup.waitForCalls(1)
        #expect(calls == [.init(port: 42_990, configuredOrigin: origin, configureIfNeeded: false)])
        await fixture.setup.finishCall(0, with: .success("https://manual.example.ts.net"))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.tailnetOrigin == origin)
        #expect(fixture.service.canIssueNativePairingOffer)
    }

    @MainActor
    @Test func disableAndListenerFailureRejectLateSetupCompletion() async throws {
        for listenerFails in [false, true] {
            let fixture = try RemoteAccessTailnetSetupFixture()
            defer { fixture.cleanup() }
            fixture.service.setEnabledFromSettings(true, persist: false)
            fixture.server.reportReady(port: 42_990)
            _ = try await fixture.setup.waitForCalls(1)
            if listenerFails {
                fixture.server.reportFailure()
            } else {
                fixture.service.setEnabled(false, persist: false)
            }
            await fixture.setup.finishCall(0, with: .success("https://late.example.ts.net"))
            try await fixture.waitForState(.unchecked)
            await Task.yield()
            #expect(fixture.service.tailnetOrigin.isEmpty)
            #expect(fixture.service.isReady == false)
            #expect(fixture.service.canIssueNativePairingOffer == false)
            #expect(fixture.service.currentNativePairingOffer == nil)
        }
    }

    @MainActor
    @Test func originEditRejectsLateSetupCompletionAndPreservesManualPairing() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture()
        defer { fixture.cleanup() }
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        fixture.service.tailnetOrigin = "https://manual.example.ts.net"
        await fixture.setup.finishCall(0, with: .success("https://late.example.ts.net"))
        try await fixture.waitForState(.unchecked)
        await Task.yield()
        #expect(fixture.service.tailnetOrigin == "https://manual.example.ts.net")
        #expect(fixture.service.canIssueNativePairingOffer)
        fixture.service.issueNativePairingOffer()
        #expect(fixture.service.currentNativePairingOffer?.qrPayload.gatewayURL.absoluteString == "https://manual.example.ts.net")
    }

    @MainActor
    @Test func retryWaitsForCancelledAttemptAndRejectsItsLateFailure() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture()
        defer { fixture.cleanup() }
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        fixture.service.setUpTailnetAccess()
        fixture.service.verifyTailnetSetupIfNeeded()
        await Task.yield()
        #expect(await fixture.setup.calls.count == 1)
        #expect(fixture.service.canIssueNativePairingOffer == false)

        // The fixture deliberately ignores cancellation until it is released.
        await fixture.setup.finishCall(0, with: .failure(.funnelEnabled))
        _ = try await fixture.setup.waitForCalls(2)
        #expect(fixture.service.tailnetSetupState == .configuring)
        #expect(await fixture.setup.maximumActiveCallCount == 1)
        await fixture.setup.finishCall(1, with: .success("https://retry.example.ts.net"))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.tailnetOrigin == "https://retry.example.ts.net")
    }

    @MainActor
    @Test func explicitSetupReplacesReadOnlyVerificationWithoutOverlappingCalls() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(initiallyEnabled: true)
        defer { fixture.cleanup() }
        fixture.server.reportReady(port: 42_990)
        fixture.service.verifyTailnetSetupIfNeeded()
        _ = try await fixture.setup.waitForCalls(1)
        fixture.service.setUpTailnetAccess()
        await fixture.setup.finishCall(0, with: .failure(.notConfigured))
        let calls = try await fixture.setup.waitForCalls(2)
        #expect(calls.map(\.configureIfNeeded) == [false, true])
        #expect(await fixture.setup.maximumActiveCallCount == 1)
        await fixture.setup.finishCall(1, with: .success("https://retry.example.ts.net"))
        try await fixture.waitForState(.configured)
    }

    @MainActor
    @Test func setupFailuresGatePairingWithoutStoppingExistingClients() async throws {
        for error: TailscaleServeSetupError in [.notConfigured, .originMismatch, .portInUse(443), .funnelEnabled, .statusUnavailable] {
            let fixture = try RemoteAccessTailnetSetupFixture(origin: "https://manual.example.ts.net")
            defer { fixture.cleanup() }
            fixture.service.setEnabledFromSettings(true, persist: false)
            fixture.server.reportReady(port: 42_990)
            fixture.server.reportWebSocketCounts(total: 1, native: 1)
            _ = try await fixture.setup.waitForCalls(1)
            fixture.service.issueNativePairingOffer()
            #expect(fixture.service.currentNativePairingOffer == nil)
            await fixture.setup.finishCall(0, with: .failure(error))
            try await fixture.waitForState(.failed(error))
            #expect(fixture.service.activationState == .ready(port: 42_990))
            #expect(fixture.service.connectedNativeClientCount == 1)
            #expect(fixture.server.stopCallCount == 0)
            #expect(fixture.service.canIssueNativePairingOffer == (error == .statusUnavailable))
            fixture.service.issueNativePairingOffer()
            #expect((fixture.service.currentNativePairingOffer != nil) == (error == .statusUnavailable))
        }
    }

    @MainActor
    @Test func approvalLinkSurvivesRepeatedSettingsVerification() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture()
        defer { fixture.cleanup() }
        let approvalURL = try #require(URL(string: "https://login.tailscale.com/admin/serve"))
        let error = TailscaleServeSetupError.approvalRequired(approvalURL)
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        await fixture.setup.finishCall(0, with: .failure(error))
        try await fixture.waitForState(.failed(error))

        fixture.service.verifyTailnetSetupIfNeeded()
        fixture.service.verifyTailnetSetupIfNeeded()
        await Task.yield()
        #expect(await fixture.setup.calls.count == 1)
        #expect(fixture.service.tailnetSetupState == .failed(error))
        #expect(fixture.service.tailnetSetupState.approvalURL == approvalURL)
        #expect(fixture.service.canIssueNativePairingOffer == false)
    }

    @MainActor
    @Test func originEditPreservesFunnelBlockUntilExplicitSetupSucceeds() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(origin: "https://manual.example.ts.net")
        defer { fixture.cleanup() }
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        await fixture.setup.finishCall(0, with: .failure(.funnelEnabled))
        try await fixture.waitForState(.failed(.funnelEnabled))

        fixture.service.tailnetOrigin = "https://updated.example.ts.net"
        fixture.service.verifyTailnetSetupIfNeeded()
        fixture.service.issueNativePairingOffer()
        await Task.yield()
        #expect(await fixture.setup.calls.count == 1)
        #expect(fixture.service.tailnetSetupState == .failed(.funnelEnabled))
        #expect(fixture.service.canIssueNativePairingOffer == false)
        #expect(fixture.service.currentNativePairingOffer == nil)

        fixture.service.setUpTailnetAccess()
        let calls = try await fixture.setup.waitForCalls(2)
        #expect(calls.last == .init(port: 42_990, configuredOrigin: "https://updated.example.ts.net", configureIfNeeded: true))
        await fixture.setup.finishCall(1, with: .success("https://updated.example.ts.net"))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.canIssueNativePairingOffer)
    }

    @MainActor
    @Test func manualPairingOfferSurvivesRepeatedSettingsVerificationAfterUnknownFailure() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(initiallyEnabled: true, origin: "https://manual.example.ts.net")
        defer { fixture.cleanup() }
        fixture.server.reportReady(port: 42_990)
        fixture.service.verifyTailnetSetupIfNeeded()
        _ = try await fixture.setup.waitForCalls(1)
        await fixture.setup.finishCall(0, with: .failure(.statusUnavailable))
        try await fixture.waitForState(.failed(.statusUnavailable))
        fixture.service.issueNativePairingOffer()
        let offer = try #require(fixture.service.currentNativePairingOffer)

        fixture.service.verifyTailnetSetupIfNeeded()
        fixture.service.verifyTailnetSetupIfNeeded()
        await Task.yield()
        #expect(await fixture.setup.calls.count == 1)
        #expect(fixture.service.tailnetSetupState == .failed(.statusUnavailable))
        #expect(fixture.service.currentNativePairingOffer?.id == offer.id)
        #expect(fixture.service.canIssueNativePairingOffer)
    }

    @MainActor
    @Test func selectedCustomOriginPersistsThroughEnableAndReadOnlyRestart() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture()
        defer { fixture.cleanup() }
        let chosenOrigin = "https://custom.example.ts.net:8443"
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        await fixture.setup.finishCall(0, with: .success(chosenOrigin))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.tailnetOrigin == chosenOrigin)
        fixture.service.issueNativePairingOffer()
        #expect(fixture.service.currentNativePairingOffer?.qrPayload.gatewayURL.absoluteString == chosenOrigin)

        fixture.service.setEnabled(false, persist: false)
        fixture.service.setEnabled(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        fixture.service.verifyTailnetSetupIfNeeded()
        let calls = try await fixture.setup.waitForCalls(2)
        #expect(calls.last == .init(port: 42_990, configuredOrigin: chosenOrigin, configureIfNeeded: false))
        await fixture.setup.finishCall(1, with: .success(chosenOrigin))
        try await fixture.waitForState(.configured)
        fixture.service.setEnabled(false, persist: false)

        let restored = try fixture.makeRestoredService()
        defer { restored.service.setEnabled(false, persist: false) }
        #expect(restored.service.tailnetOrigin == chosenOrigin)
        fixture.server.reportReady(port: 42_990)
        await Task.yield()
        #expect(await fixture.setup.calls.count == 2)
        restored.service.verifyTailnetSetupIfNeeded()
        let restoredCalls = try await fixture.setup.waitForCalls(3)
        #expect(restoredCalls.last == .init(port: 42_990, configuredOrigin: chosenOrigin, configureIfNeeded: false))
        await fixture.setup.finishCall(2, with: .success(chosenOrigin))
        await SessionRuntimeStoreTestSupport.waitUntil { restored.service.tailnetSetupState == .configured }
        #expect(restored.service.tailnetSetupState == .configured)
        restored.service.issueNativePairingOffer()
        #expect(restored.service.currentNativePairingOffer?.qrPayload.gatewayURL.absoluteString == chosenOrigin)
    }

    @MainActor
    @Test func savedDefaultOriginIsNeverRewrittenByASetupResultOnAnotherPort() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(origin: "https://saved.example.ts.net")
        defer { fixture.cleanup() }
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        let calls = try await fixture.setup.waitForCalls(1)
        #expect(calls.first?.configuredOrigin == "https://saved.example.ts.net")
        await fixture.setup.finishCall(0, with: .success("https://saved.example.ts.net:8443"))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.tailnetOrigin == "https://saved.example.ts.net")
        fixture.service.issueNativePairingOffer()
        #expect(fixture.service.currentNativePairingOffer?.qrPayload.gatewayURL.absoluteString == "https://saved.example.ts.net")
    }

    @MainActor
    @Test func unpairedSavedPortConflictCanRecoverByClearingThenRetrying() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(origin: "https://saved.example.ts.net")
        defer { fixture.cleanup() }
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        await fixture.setup.finishCall(0, with: .failure(.portInUse(443)))
        try await fixture.waitForState(.failed(.portInUse(443)))
        #expect(fixture.statusPresentation.detail.contains("clear Tailnet origin"))
        #expect(fixture.statusPresentation.detail.contains("Do not use Detect"))
        #expect(fixture.service.tailnetOrigin == "https://saved.example.ts.net")

        fixture.service.tailnetOrigin = ""
        #expect(fixture.service.canIssueNativePairingOffer == false)
        #expect(await fixture.setup.calls.count == 1)
        fixture.service.setUpTailnetAccess()
        let calls = try await fixture.setup.waitForCalls(2)
        #expect(calls.last?.configuredOrigin == "")
        await fixture.setup.finishCall(1, with: .success("https://saved.example.ts.net:8443"))
        try await fixture.waitForState(.configured)
        #expect(fixture.service.tailnetOrigin == "https://saved.example.ts.net:8443")
        fixture.service.issueNativePairingOffer()
        #expect(fixture.service.currentNativePairingOffer?.qrPayload.gatewayURL.port == 8443)
    }

    @MainActor
    @Test func pairedDeviceAndCredentialSurviveSavedPortFailureDisableAndRetry() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(origin: "https://paired.example.ts.net", hasPairedDevice: true)
        defer { fixture.cleanup() }
        let deviceID = try #require(fixture.pairedDeviceID)
        #expect(fixture.service.devices.contains { $0.id == deviceID && !$0.isRevoked })
        #expect(try fixture.currentDeviceResponse(from: fixture.handler).device.id == deviceID)
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        await fixture.setup.finishCall(0, with: .failure(.portInUse(443)))
        try await fixture.waitForState(.failed(.portInUse(443)))
        #expect(fixture.statusPresentation.detail.contains("clear Tailnet origin") == false)
        #expect(fixture.statusPresentation.detail.contains("Restore the Toastty mapping"))
        #expect(try fixture.currentDeviceResponse(from: fixture.handler).device.id == deviceID)
        fixture.service.setEnabled(false, persist: false)
        #expect(fixture.service.devices.contains { $0.id == deviceID && !$0.isRevoked })

        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        let calls = try await fixture.setup.waitForCalls(2)
        #expect(calls.last?.configuredOrigin == "https://paired.example.ts.net")
        await fixture.setup.finishCall(1, with: .success("https://paired.example.ts.net"))
        try await fixture.waitForState(.configured)
        #expect(try fixture.currentDeviceResponse(from: fixture.handler).device.id == deviceID)
        fixture.service.setEnabled(false, persist: false)

        let restored = try fixture.makeRestoredService()
        defer { restored.service.setEnabled(false, persist: false) }
        #expect(restored.service.devices.contains { $0.id == deviceID && !$0.isRevoked })
        #expect(try fixture.currentDeviceResponse(from: restored.handler).device.id == deviceID)
    }

    @MainActor
    @Test func revokedDevicesPermitRecoveryButPendingBrowserPairingDoesNot() async throws {
        let fixture = try RemoteAccessTailnetSetupFixture(origin: "https://paired.example.ts.net", hasPairedDevice: true)
        defer { fixture.cleanup() }
        let deviceID = try #require(fixture.pairedDeviceID)
        fixture.service.revokeDevice(deviceID)
        fixture.service.setEnabledFromSettings(true, persist: false)
        fixture.server.reportReady(port: 42_990)
        _ = try await fixture.setup.waitForCalls(1)
        await fixture.setup.finishCall(0, with: .failure(.portInUse(443)))
        try await fixture.waitForState(.failed(.portInUse(443)))
        #expect(fixture.statusPresentation.detail.contains("clear Tailnet origin"))
        fixture.service.issuePairingCode()
        #expect(fixture.service.currentPairingCode != nil)
        #expect(fixture.statusPresentation.detail.contains("clear Tailnet origin") == false)
    }

    @MainActor
    @Test func handlerAcceptsOnlyTheCanonicalSavedHTTPSOriginIncludingItsPort() throws {
        let cases: [(String, String, [String])] = [
            ("HTTPS://CUSTOM.EXAMPLE.TS.NET:8443/", "https://custom.example.ts.net:8443", [
                "https://custom.example.ts.net", "https://custom.example.ts.net:8444", "https://another.example.ts.net:8443",
            ]),
            ("https://default.example.ts.net:443/", "https://default.example.ts.net", [
                "https://default.example.ts.net:8443", "https://another.example.ts.net",
            ]),
        ]
        for (savedOrigin, canonicalOrigin, rejectedOrigins) in cases {
            let fixture = try RemoteAccessTailnetSetupFixture(origin: savedOrigin)
            defer { fixture.cleanup() }
            #expect(try fixture.responseStatus(origin: canonicalOrigin) == 404)
            if canonicalOrigin == "https://default.example.ts.net" {
                #expect(try fixture.responseStatus(origin: "https://default.example.ts.net:443") == 404)
            }
            for origin in rejectedOrigins {
                #expect(try fixture.responseStatus(origin: origin) == 403)
            }
        }
    }
}

@MainActor
private final class RemoteAccessTailnetSetupFixture {
    let setup = RemoteAccessTailnetSetupSpy()
    let server = RemoteAccessGatewayServerSpy()
    let service: RemoteAccessService
    let handler: RemoteGatewayRequestHandler
    let pairedDeviceID: UUID?
    private let nativeCredential: String?
    private let originalOrigin: String
    private let runtimePaths: ToasttyRuntimePaths
    private let runtimeHome = "/tmp/toastty-tailnet-setup-lifecycle-\(UUID().uuidString)"

    init(initiallyEnabled: Bool = false, origin: String = "", hasPairedDevice: Bool = false) throws {
        runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: "/tmp/toastty-remote-access-test-home",
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome]
        )
        if hasPairedDevice {
            let deviceStore = RemoteDeviceStore(fileURL: runtimePaths.remoteAccessDevicesFileURL)
            let gatewayURL = try #require(RemoteAccessService.publicGatewayURL(from: origin))
            let offer = try deviceStore.issueNativePairingOffer(gatewayURL: gatewayURL, at: .now)
            guard case .paired(let device, let credential) = try deviceStore.redeemNativePairingOffer(
                using: .qr(offerID: offer.id, secret: offer.qrPayload.secret),
                deviceName: "Fixture phone", tailscaleLogin: "fixture@example.com", at: .now
            ) else { throw CocoaError(.coderValueNotFound) }
            pairedDeviceID = device.id
            nativeCredential = credential
        } else {
            pairedDeviceID = nil
            nativeCredential = nil
        }
        let components = try Self.makeService(
            runtimePaths: runtimePaths, setup: setup, server: server, initiallyEnabled: initiallyEnabled
        )
        service = components.0
        handler = components.1
        originalOrigin = service.tailnetOrigin
        service.tailnetOrigin = origin
    }

    private static func makeService(
        runtimePaths: ToasttyRuntimePaths,
        setup: RemoteAccessTailnetSetupSpy,
        server: RemoteAccessGatewayServerSpy,
        initiallyEnabled: Bool
    ) throws -> (RemoteAccessService, RemoteGatewayRequestHandler) {
        var capturedHandler: RemoteGatewayRequestHandler?
        let service = RemoteAccessService(
            store: AppStore(state: .bootstrap(), persistTerminalFontPreference: false),
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            sessionRuntimeStore: SessionRuntimeStore(),
            terminalRuntimeRegistry: TerminalRuntimeRegistry(),
            runtimePaths: runtimePaths,
            port: 42_990,
            initiallyEnabled: initiallyEnabled,
            tailnetServeSetup: { port, configuredOrigin, configureIfNeeded in
                try await setup.run(port: port, configuredOrigin: configuredOrigin, configureIfNeeded: configureIfNeeded)
            },
            gatewayServerFactory: {
                capturedHandler = $0
                return server
            }
        )
        return (service, try #require(capturedHandler))
    }

    func makeRestoredService() throws -> (service: RemoteAccessService, handler: RemoteGatewayRequestHandler) {
        try Self.makeService(runtimePaths: runtimePaths, setup: setup, server: server, initiallyEnabled: true)
    }

    var statusPresentation: RemoteAccessConnectionStatusPresentation {
        .make(
            activationState: service.activationState,
            tailnetSetupState: service.tailnetSetupState,
            connectedNativeClientCount: service.connectedNativeClientCount,
            hasPairedNativeDevice: service.devices.contains { $0.authKind == .native && !$0.isRevoked },
            hasUnrevokedDevice: service.devices.contains { !$0.isRevoked },
            hasPendingPairing: service.currentPairingCode != nil || service.currentNativePairingOffer != nil
        )
    }

    func responseStatus(origin: String) throws -> Int {
        guard case .respond(let response) = handler.handle(
            .init(method: "GET", path: "/unknown-fixture-route", headers: ["origin": origin], body: Data()), at: .now
        ) else { throw CocoaError(.coderValueNotFound) }
        return response.status
    }

    func currentDeviceResponse(from handler: RemoteGatewayRequestHandler) throws -> RemoteGatewayCurrentDeviceResponse {
        let credential = try #require(nativeCredential)
        guard case .respond(let response) = handler.handle(.init(
            method: "GET", path: "/v1/native-device",
            headers: ["authorization": "Bearer \(credential)", "tailscale-user-login": "fixture@example.com"], body: Data()
        ), at: .now) else { throw CocoaError(.coderValueNotFound) }
        #expect(response.status == 200)
        return try ConversationEventCoding.makeDecoder().decode(RemoteGatewayCurrentDeviceResponse.self, from: response.body)
    }

    func waitForState(_ expected: RemoteAccessTailnetSetupState) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.tailnetSetupState != expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(service.tailnetSetupState == expected)
    }

    func cleanup() {
        service.setEnabled(false, persist: false)
        service.tailnetOrigin = originalOrigin
        try? FileManager.default.removeItem(atPath: runtimeHome)
    }
}

private actor RemoteAccessTailnetSetupSpy {
    struct Call: Equatable, Sendable {
        let port: UInt16
        let configuredOrigin: String
        let configureIfNeeded: Bool
    }
    private(set) var calls: [Call] = []
    private(set) var maximumActiveCallCount = 0
    private var completions: [Int: CheckedContinuation<String, any Error>] = [:]

    func run(port: UInt16, configuredOrigin: String, configureIfNeeded: Bool) async throws -> String {
        let index = calls.count
        calls.append(.init(port: port, configuredOrigin: configuredOrigin, configureIfNeeded: configureIfNeeded))
        return try await withCheckedThrowingContinuation { completion in
            completions[index] = completion
            maximumActiveCallCount = max(maximumActiveCallCount, completions.count)
        }
    }

    func waitForCalls(_ count: Int) async throws -> [Call] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while calls.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(calls.count == count)
        guard calls.count == count else { throw CocoaError(.coderValueNotFound) }
        return calls
    }

    func finishCall(_ index: Int, with result: Result<String, TailscaleServeSetupError>) {
        guard let completion = completions.removeValue(forKey: index) else {
            Issue.record("Expected a pending Tailscale setup call")
            return
        }
        completion.resume(with: result.mapError { $0 as any Error })
    }
}

struct RemoteAccessServiceSafetyTests {
    @MainActor
    @Test func codexTerminalPermissionWaitSendsOneExistingApprovalAlertWhenAway() async throws {
        let relay = RemotePushRelaySpy()
        let configuration = try #require(RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!))
        let presence = MainActorValue(RemotePushMacPresence(screenIsLocked: false, idleSeconds: 0))
        let fixture = try RemoteBootstrapFixture(
            statusKind: .working, codexStatusTrackingSource: .hooks, pairNativeDevice: true,
            pushConfiguration: configuration, pushRelay: relay, pushMacPresence: { presence.value }
        )
        defer { fixture.removeRuntimeFiles() }
        let store = fixture.sessionRuntimeStore
        store.bind(store: fixture.store)
        let workspaceID = try #require(fixture.summary.placement.workspaceID)
        try #require(fixture.store.send(.setWorkspaceTaskID(workspaceID: workspaceID, taskID: UUID())))
        try fixture.setPushRegistration(.init(registrationID: UUID(), sendToken: String(repeating: "A", count: 43),
                                              relayID: configuration.relayID))
        let wait = TerminalProgramStatusEvent.report(.init(state: .blocked, app: "codex",
                                                           title: "Private", message: "Private", kind: .permission))
        store.handleProgramStatusEvent(wait, panelID: fixture.panelID)
        presence.value = .init(screenIsLocked: true, idleSeconds: 0)
        store.handleProgramStatusEvent(wait, panelID: fixture.panelID)
        store.handleProgramStatusEvent(.report(.init(state: .working, app: "codex")), panelID: fixture.panelID)
        store.handleProgramStatusEvent(wait, panelID: fixture.panelID)
        store.handleProgramStatusEvent(wait, panelID: fixture.panelID)
        let snapshot = try #require(fixture.service.facadeConversationSnapshot(for: fixture.conversationID, at: .now))
        #expect(snapshot.summary.presentationStatus == .needsApproval)
        #expect(snapshot.pendingInteractions.isEmpty)
        store.updateStatus(sessionID: fixture.sessionID, status: .init(kind: .needsApproval, summary: "Needs approval"),
                           at: .now)
        await SessionRuntimeStoreTestSupport.waitUntil { relay.notifications.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(relay.notifications.map(\.status) == [.needsApproval])
        #expect(relay.notifications.first?.conversationID == fixture.conversationID)
        #expect(relay.notifications.first?.sessionTitle == fixture.summary.title)
    }

    @MainActor
    @Test func activeMacDropsEventsWithoutReplayingThemWhenAway() async throws {
        let relay = RemotePushRelaySpy()
        let configuration = RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!)!
        let presence = MainActorValue(RemotePushMacPresence(screenIsLocked: false, idleSeconds: 0))
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true, pushConfiguration: configuration,
            pushRelay: relay, pushMacPresence: { presence.value })
        defer { fixture.removeRuntimeFiles() }
        try fixture.setPushRegistration(.init(registrationID: UUID(), sendToken: String(repeating: "A", count: 43), relayID: configuration.relayID))
        let pushHandler = fixture.sessionRuntimeStore.onActionableEvent
        var acceptedEvents: [ManagedSessionActionableEvent] = []
        fixture.sessionRuntimeStore.onActionableEvent = { event in
            acceptedEvents.append(event)
            pushHandler?(event)
        }
        func status(_ kind: SessionStatusKind, at offset: TimeInterval) {
            fixture.sessionRuntimeStore.updateStatus(sessionID: fixture.sessionID,
                status: .init(kind: kind, summary: kind.rawValue), at: fixture.confirmedAt.addingTimeInterval(offset))
        }
        status(.working, at: 1)
        status(.ready, at: 2)
        presence.value = .init(screenIsLocked: false, idleSeconds: 120)
        status(.ready, at: 3) // A duplicate after walking away must not replay the dropped event.
        status(.working, at: 4)
        status(.ready, at: 5)
        let readyEvent = try #require(acceptedEvents.first { $0.timestamp == fixture.confirmedAt.addingTimeInterval(5) })
        await SessionRuntimeStoreTestSupport.waitUntil { relay.notifications.contains { $0.eventID == readyEvent.eventID } }
        #expect(acceptedEvents.map(\.timestamp) == [2.0, 5.0].map { fixture.confirmedAt.addingTimeInterval($0) })
        #expect(relay.notifications.map(\.eventID) == [readyEvent.eventID])

        presence.value = .init(screenIsLocked: false, idleSeconds: 0)
        status(.working, at: 6)
        status(.needsApproval, at: 7)
        presence.value = .init(screenIsLocked: true, idleSeconds: 0)
        status(.needsApproval, at: 8)
        status(.working, at: 9)
        status(.needsApproval, at: 10)
        let approvalEvent = try #require(acceptedEvents.first { $0.timestamp == fixture.confirmedAt.addingTimeInterval(10) })
        await SessionRuntimeStoreTestSupport.waitUntil { relay.notifications.contains { $0.eventID == approvalEvent.eventID } }
        // Allow already-scheduled sends to finish before checking for unexpected delivery.
        try await Task.sleep(for: .milliseconds(50))
        #expect(acceptedEvents.map(\.timestamp) == [2.0, 5.0, 7.0, 10.0].map { fixture.confirmedAt.addingTimeInterval($0) })
        #expect(relay.notifications.map(\.eventID) == [readyEvent.eventID, approvalEvent.eventID])
        #expect(relay.notifications.map(\.status) == [.ready, .needsApproval])
    }

    @MainActor
    @Test func acceptedSessionEventSendsDurableConversationAndCurrentTitle() async throws {
        let relay = RemotePushRelaySpy()
        let configuration = RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!)!
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true, pushConfiguration: configuration, pushRelay: relay)
        defer { fixture.removeRuntimeFiles() }
        let registration = RemoteGatewayPushRegistration(registrationID: UUID(), sendToken: Data(repeating: 1, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: ""), relayID: configuration.relayID)
        try fixture.setPushRegistration(registration)
        let title = fixture.summary.title
        fixture.sessionRuntimeStore.updateStatus(sessionID: fixture.sessionID, status: .init(kind: .working, summary: "Working"), at: fixture.confirmedAt.addingTimeInterval(1))
        fixture.sessionRuntimeStore.updateStatus(sessionID: fixture.sessionID, status: .init(kind: .ready, summary: "Ready", detail: "Private details"), at: fixture.confirmedAt.addingTimeInterval(2))
        await SessionRuntimeStoreTestSupport.waitUntil { relay.notifications.count == 1 }
        let sent = try #require(relay.notifications.first)
        #expect(sent.conversationID == fixture.conversationID)
        #expect(sent.sessionTitle == title)
        #expect(sent.status == .ready)
        #expect(relay.registrations.first?.registrationID == registration.registrationID)

        let event = ManagedSessionActionableEvent(eventID: UUID(), kind: .needsApproval, timestamp: .now, sessionID: "stale-session", agent: .codex, workspaceID: fixture.summary.placement.workspaceID!, panelID: fixture.panelID)
        fixture.sessionRuntimeStore.onActionableEvent?(event)
        fixture.service.setEnabled(false, persist: false)
        fixture.sessionRuntimeStore.onActionableEvent?(.init(eventID: UUID(), kind: .needsApproval, timestamp: .now, sessionID: fixture.sessionID, agent: .codex, workspaceID: event.workspaceID, panelID: fixture.panelID))
        await Task.yield()
        #expect(relay.notifications.count == 1)
    }

    @MainActor
    @Test func temporaryRelayFailureKeepsGrantButDeadGrantClearsDurablyAndRetainsCleanup() async throws {
        let relay = RemotePushRelaySpy()
        relay.sendOutcome = .dropped
        let configuration = RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!)!
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true, pushConfiguration: configuration, pushRelay: relay)
        defer { fixture.removeRuntimeFiles() }
        let registration = RemoteGatewayPushRegistration(registrationID: UUID(), sendToken: Data(repeating: 2, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: ""), relayID: configuration.relayID)
        try fixture.setPushRegistration(registration)
        func event() -> ManagedSessionActionableEvent {
            .init(eventID: UUID(), kind: .needsApproval, timestamp: .now, sessionID: fixture.sessionID, agent: .codex, workspaceID: fixture.summary.placement.workspaceID!, panelID: fixture.panelID)
        }
        fixture.sessionRuntimeStore.onActionableEvent?(event())
        await SessionRuntimeStoreTestSupport.waitUntil { relay.notifications.count == 1 }
        #expect(try fixture.pushConfigurationResponse().registrationID == registration.registrationID)
        relay.sendOutcome = .registrationUnavailable
        fixture.sessionRuntimeStore.onActionableEvent?(event())
        await SessionRuntimeStoreTestSupport.waitUntil { relay.revoked.count == 1 }
        #expect(try fixture.pushConfigurationResponse().registrationID == nil)
        let runtimePaths = ToasttyRuntimePaths.resolve(homeDirectoryPath: "/tmp", environment: [ToasttyRuntimePaths.environmentKey: fixture.runtimeHome])
        #expect(RemoteDeviceStore(fileURL: runtimePaths.remoteAccessDevicesFileURL).pendingPushCleanup.map(\.registrationID) == [registration.registrationID])
        relay.revokeSucceeds = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await SessionRuntimeStoreTestSupport.waitUntil { relay.revoked.count == 2 }
        await Task.yield()
        #expect(RemoteDeviceStore(fileURL: runtimePaths.remoteAccessDevicesFileURL).pendingPushCleanup.isEmpty)
        #expect(relay.notifications.count == 2)
    }

    @MainActor
    @Test func revocationBeforeQueuedSendPreventsDeliveryAndLateFailurePreservesReplacement() async throws {
        let relay = RemotePushRelaySpy()
        relay.holdSend = true
        let configuration = RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!)!
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true, pushConfiguration: configuration, pushRelay: relay)
        defer { fixture.removeRuntimeFiles() }
        let first = RemoteGatewayPushRegistration(registrationID: UUID(), sendToken: String(repeating: "A", count: 43), relayID: configuration.relayID)
        try fixture.setPushRegistration(first)
        let workspaceID = try #require(fixture.summary.placement.workspaceID)
        func event() -> ManagedSessionActionableEvent {
            .init(eventID: UUID(), kind: .needsApproval, timestamp: .now, sessionID: fixture.sessionID, agent: .codex, workspaceID: workspaceID, panelID: fixture.panelID)
        }
        fixture.sessionRuntimeStore.onActionableEvent?(event())
        await SessionRuntimeStoreTestSupport.waitUntil { relay.sendContinuation != nil }
        let replacement = RemoteGatewayPushRegistration(registrationID: UUID(), sendToken: String(repeating: "A", count: 43), relayID: configuration.relayID)
        try fixture.setPushRegistration(replacement)
        relay.sendContinuation?.resume(returning: .registrationUnavailable)
        relay.sendContinuation = nil
        await Task.yield()
        #expect(try fixture.pushConfigurationResponse().registrationID == replacement.registrationID)
        relay.holdSend = false
        fixture.sessionRuntimeStore.onActionableEvent?(event())
        fixture.service.revokeDevice(try #require(fixture.service.devices.first { $0.authKind == .native }?.id))
        await Task.yield()
        #expect(relay.notifications.count == 1)
    }

    @MainActor
    @Test func boundedCleanupRotationReachesLaterRecordsAfterOldRelayFailures() async throws {
        let relay = RemotePushRelaySpy()
        let configuration = RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!)!
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true, pushConfiguration: configuration, pushRelay: relay, pendingPushCleanupCount: 17)
        defer { fixture.removeRuntimeFiles() }
        await SessionRuntimeStoreTestSupport.waitUntil { relay.revoked.count == 16 }
        #expect(Set(relay.revoked.map(\.registrationID)).count == 16)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await SessionRuntimeStoreTestSupport.waitUntil { relay.revoked.count == 32 }
        #expect(Set(relay.revoked.map(\.registrationID)).count == 17)
        let paths = ToasttyRuntimePaths.resolve(homeDirectoryPath: "/tmp", environment: [ToasttyRuntimePaths.environmentKey: fixture.runtimeHome])
        #expect(RemoteDeviceStore(fileURL: paths.remoteAccessDevicesFileURL).pendingPushCleanup.count == 17)
    }

    @MainActor
    @Test func stalledDeviceDoesNotDelayAnotherEnrolledDevice() async throws {
        let relay = RemotePushRelaySpy()
        let configuration = RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!)!
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true, pushConfiguration: configuration, pushRelay: relay)
        defer { fixture.removeRuntimeFiles() }
        defer {
            relay.sendContinuation?.resume(returning: .accepted)
            relay.sendContinuation = nil
        }
        let first = RemoteGatewayPushRegistration(registrationID: UUID(), sendToken: String(repeating: "A", count: 43), relayID: configuration.relayID)
        try fixture.setPushRegistration(first)
        let secondID = try fixture.pairAnotherPushDevice(configuration: configuration)
        relay.holdSend = true
        relay.heldRegistrationID = first.registrationID
        fixture.sessionRuntimeStore.onActionableEvent?(.init(eventID: UUID(), kind: .needsApproval, timestamp: .now,
            sessionID: fixture.sessionID, agent: .codex, workspaceID: try #require(fixture.summary.placement.workspaceID), panelID: fixture.panelID))
        await SessionRuntimeStoreTestSupport.waitUntil { relay.notifications.count == 2 }
        #expect(Set(relay.registrations.map(\.registrationID)) == [first.registrationID, secondID])
        #expect(relay.sendContinuation != nil)
    }

    @MainActor
    @Test func cleanupQueuedDuringBatchRunsWithoutAnotherForeground() async throws {
        let relay = RemotePushRelaySpy()
        relay.holdRevoke = true
        let configuration = RemotePushConfiguration(relayURL: URL(string: "https://push.example.com")!)!
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true, pushConfiguration: configuration, pushRelay: relay, pendingPushCleanupCount: 16)
        defer { fixture.removeRuntimeFiles() }
        defer {
            relay.revokeContinuation?.resume(returning: false)
            relay.revokeContinuation = nil
        }
        await SessionRuntimeStoreTestSupport.waitUntil { relay.revokeContinuation != nil }
        let registration = RemoteGatewayPushRegistration(registrationID: UUID(), sendToken: String(repeating: "A", count: 43), relayID: configuration.relayID)
        try fixture.setPushRegistration(registration)
        try fixture.setPushRegistration(nil)
        relay.holdRevoke = false
        relay.revokeContinuation?.resume(returning: false)
        relay.revokeContinuation = nil
        await SessionRuntimeStoreTestSupport.waitUntil { relay.revoked.contains { $0.registrationID == registration.registrationID } }
        #expect(relay.revoked.contains { $0.registrationID == registration.registrationID })
    }

    @MainActor
    @Test func terminalOnlyTabRenameAndResetPublishPlacementWithoutActivity() async throws {
        let fixture = try RemoteBootstrapFixture()
        defer { fixture.removeRuntimeFiles() }
        let original = fixture.summary
        let workspaceID = try #require(original.placement.workspaceID)
        let tabID = try #require(original.placement.workspaceTabID)
        #expect(fixture.service.facadeSessionList(at: .now).workspaces.allSatisfy { $0.panels.isEmpty })

        let titles: [String?] = ["iOS navigation 👩🏽‍💻", nil]
        for title in titles {
            fixture.server.removeAllBroadcasts()
            #expect(fixture.store.send(.setWorkspaceTabCustomTitle(
                workspaceID: workspaceID, tabID: tabID, title: title
            )))
            let expected = title ?? original.placement.workspaceTabTitle
            await SessionRuntimeStoreTestSupport.waitUntil {
                fixture.server.sessionListSnapshots.last?.conversations.first {
                    $0.conversationID == fixture.conversationID
                }?.placement.workspaceTabTitle == expected
            }
            let summary = try #require(fixture.server.sessionListSnapshots.last?.conversations.first {
                $0.conversationID == fixture.conversationID
            })
            #expect(summary.placement.workspaceTabID == tabID)
            #expect(summary.placement.workspaceTabTitle == expected)
            #expect(summary.title == original.title)
            #expect(summary.updatedAt == original.updatedAt)
            #expect(summary.latestSequence == original.latestSequence)
            #expect(summary.inputAvailability == original.inputAvailability)
            #expect(summary.presentationStatus == original.presentationStatus)
            #expect(fixture.service.facadeConversationSnapshot(
                for: fixture.conversationID, at: .now
            )?.summary.placement == summary.placement)
        }
    }

    @MainActor
    @Test func closedPanelSnapshotOmitsTabPlacement() throws {
        let fixture = try RemoteBootstrapFixture()
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.summary.placement.workspaceTabID != nil)
        #expect(fixture.store.send(.closePanel(panelID: fixture.panelID)))
        let snapshot = try #require(fixture.service.facadeConversationSnapshot(
            for: fixture.conversationID, at: .now
        ))
        #expect(snapshot.summary.placement.workspaceTabID == nil)
        #expect(snapshot.summary.placement.workspaceTabTitle == nil)
    }

    @MainActor
    @Test func movingConversationToAnotherWorkspacePublishesNewTabIdentity() async throws {
        let fixture = try RemoteBootstrapFixture()
        defer { fixture.removeRuntimeFiles() }
        let selection = try #require(fixture.store.state.selectedWorkspaceSelection())
        let originalTabID = try #require(fixture.summary.placement.workspaceTabID)
        #expect(fixture.store.send(.createWorkspace(windowID: selection.windowID, title: "Destination", activate: true)))
        let workspaceID = try #require(fixture.store.state.selectedWorkspaceSelection()).workspaceID
        let destination = try #require(fixture.store.state.workspacesByID[workspaceID]?.selectedTab)
        #expect(destination.id != originalTabID)
        #expect(fixture.store.send(.setWorkspaceTabCustomTitle(
            workspaceID: workspaceID, tabID: destination.id, title: "Release prep"
        )))
        let slotID = try #require(destination.layoutTree.allSlotInfos.first?.slotID)
        fixture.server.removeAllBroadcasts()
        #expect(fixture.store.send(.movePanelToWorkspace(panelID: fixture.panelID, targetWorkspaceID: workspaceID, targetSlotID: slotID)))
        await SessionRuntimeStoreTestSupport.waitUntil {
            fixture.server.sessionListSnapshots.last?.conversations.first {
                $0.conversationID == fixture.conversationID
            }?.placement.workspaceTabID == destination.id
        }
        let summary = try #require(fixture.server.sessionListSnapshots.last?.conversations.first {
            $0.conversationID == fixture.conversationID
        })
        #expect(summary.placement.panelID == fixture.panelID)
        #expect(summary.placement.workspaceID == workspaceID)
        #expect(summary.placement.workspaceTabID == destination.id)
        #expect(summary.placement.workspaceTabTitle == "Release prep")
    }

    @MainActor
    @Test func rootModelSwitchesPublishWithoutTranscriptOrInputChanges() async throws {
        let fixture = try RemoteBootstrapFixture()
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        let original = fixture.summary
        #expect(original.executionProfile == nil)

        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        // Repeated values with the same timestamp are distinct reports in
        // file order. The third report must not be deduplicated against A.
        for model in ["model-A", "model-B", "model-A"] {
            fixture.server.removeAllBroadcasts()
            let line = #"{"timestamp":"2026-08-07T10:00:05.200Z","type":"turn_context","payload":{"model":"\#(model)","effort":"high"}}"# + "\n"
            try transcript.write(contentsOf: Data(line.utf8))
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline,
                  !fixture.server.sessionListSnapshots.contains(where: { snapshot in
                      snapshot.conversations.contains {
                          $0.conversationID == fixture.conversationID && $0.executionProfile?.modelIdentifier == model
                      }
                  }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            let delivered = try #require(fixture.server.sessionListSnapshots.last?.conversations.first {
                $0.conversationID == fixture.conversationID
            })
            #expect(delivered.executionProfile == .init(modelIdentifier: model, reasoningEffort: "high"))
            #expect(delivered.latestSequence == original.latestSequence)
            #expect(delivered.inputAvailability == original.inputAvailability)
            #expect(delivered.state == original.state)
            #expect(fixture.summary.executionProfile == delivered.executionProfile)
            #expect(!fixture.server.broadcasts.contains {
                if case .conversationEvents = $0 { return true }
                return false
            })
        }
    }

    @MainActor
    @Test func workspaceInventoryCarriesSortedAnnotationsWithResolvedColors() throws {
        var state = AppState.bootstrap()
        let workspaceID = try #require(state.selectedWorkspaceSelection()?.workspaceID)
        state.workspacesByID[workspaceID]?.annotations = [
            "task-status": WorkspaceAnnotation(text: "Working"),
            "github-pr": WorkspaceAnnotation(text: "PR #12", url: "https://github.com/example/repo/pull/12"),
            "edited": WorkspaceAnnotation(text: "Hand edited", url: "file:///etc/hosts"),
        ]

        let inventory = RemoteAccessService.workspaceInventory(
            state: state, annotationColorTokens: ["github-pr": .named(.green)])
        let annotations = try #require(inventory.first { $0.id == workspaceID }?.annotations)

        #expect(annotations.map(\.key) == ["edited", "github-pr", "task-status"])
        #expect(annotations[0].url == nil, "A link the sidebar would not open is not sent")
        #expect(annotations[1].url == URL(string: "https://github.com/example/repo/pull/12"))
        #expect(annotations[1].color == "#5BA08A")
        #expect(annotations[2].color == WorkspaceAnnotationChipPalette.hexString(
            AnnotationStyleStore.fallbackColorToken(forKey: "task-status").baseHexValue))
    }

    @MainActor
    @Test func annotationSetColorChangeAndClearEachRebroadcastTheSessionList() async throws {
        let store = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let workspaceID = try #require(store.state.selectedWorkspaceSelection()?.workspaceID)
        let server = RemoteAccessGatewayServerSpy()
        let runtimeHome = "/tmp/toastty-remote-access-annotations-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: runtimeHome) }
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: "/tmp/toastty-remote-access-test-home",
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome]
        )
        let annotationStyleStore = AnnotationStyleStore(runtimePaths: runtimePaths)
        // No sessions exist, so nothing else keeps publishing session lists
        // after setup; without the style-store subscription the color step
        // times out.
        let service = RemoteAccessService(
            store: store,
            annotationStyleStore: annotationStyleStore,
            sessionRuntimeStore: SessionRuntimeStore(),
            terminalRuntimeRegistry: TerminalRuntimeRegistry(),
            runtimePaths: runtimePaths,
            port: 42_995,
            initiallyEnabled: false,
            gatewayServerFactory: { _ in server }
        )
        defer { service.setEnabled(false, persist: false) }
        service.setEnabled(true, persist: false)
        server.reportReady(port: 42_995)

        server.removeAllBroadcasts()
        #expect(store.send(.setWorkspaceAnnotation(
            workspaceID: workspaceID,
            key: "github-pr",
            annotation: WorkspaceAnnotation(text: "PR #12", url: "https://github.com/example/repo/pull/12")
        )))
        let set = try await Self.deliveredAnnotations(in: workspaceID, from: server) { !$0.isEmpty }
        #expect(set.map(\.text) == ["PR #12"])

        // A color-only change never touches AppState.
        server.removeAllBroadcasts()
        #expect(try annotationStyleStore.setColor(.named(.red), forKey: "github-pr"))
        let recolored = try await Self.deliveredAnnotations(in: workspaceID, from: server) { !$0.isEmpty }
        #expect(recolored.map(\.color) == ["#E55C5C"])

        server.removeAllBroadcasts()
        #expect(store.send(.clearWorkspaceAnnotation(workspaceID: workspaceID, key: "github-pr")))
        let cleared = try await Self.deliveredAnnotations(in: workspaceID, from: server) { $0.isEmpty }
        #expect(cleared.isEmpty)
    }

    @MainActor
    @Test func remoteDoneMarksOnlySubspacesAndRebroadcastsTheNestedWorkspace() async throws {
        let store = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let windowID = try #require(store.state.windows.first?.id)
        let parentID = try #require(store.state.selectedWorkspaceSelection()?.workspaceID)
        #expect(store.send(.createWorkspace(windowID: windowID, title: "task", activate: false)))
        let subspaceID = try #require(store.state.windows.first?.workspaceIDs.last)
        #expect(subspaceID != parentID)
        #expect(store.send(.setWorkspaceParent(
            workspaceID: subspaceID, parentWorkspaceID: parentID, spawningSessionID: "session-1")))
        #expect(store.send(.setWorkspaceAnnotation(
            workspaceID: subspaceID,
            key: "github-pr",
            annotation: WorkspaceAnnotation(text: "PR #12", url: "https://github.com/example/repo/pull/12")
        )))

        let server = RemoteAccessGatewayServerSpy()
        let runtimeHome = "/tmp/toastty-remote-access-done-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: runtimeHome) }
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: "/tmp/toastty-remote-access-test-home",
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome]
        )
        let service = RemoteAccessService(
            store: store,
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            sessionRuntimeStore: SessionRuntimeStore(),
            terminalRuntimeRegistry: TerminalRuntimeRegistry(),
            runtimePaths: runtimePaths,
            port: 42_996,
            initiallyEnabled: false,
            gatewayServerFactory: { _ in server }
        )
        defer { service.setEnabled(false, persist: false) }
        service.setEnabled(true, persist: false)
        server.reportReady(port: 42_996)
        let device = RemoteDeviceRecord(name: "Phone", scopes: [.read, .send], createdAt: Date())
        func delivered(
            where isExpected: (RemoteWorkspaceSummary) -> Bool
        ) async throws -> RemoteWorkspaceSummary {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                if let summary = server.sessionListSnapshots.last?
                    .workspaces.first(where: { $0.id == subspaceID }),
                   isExpected(summary) {
                    return summary
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CocoaError(.coderValueNotFound)
        }

        // A top-level workspace cannot hold a done mark.
        #expect(service.setWorkspaceDone(.init(workspaceID: parentID, done: true), device: device) == .notSubspace)
        #expect(service.setWorkspaceDone(.init(workspaceID: UUID(), done: true), device: device) == .workspaceNotFound)

        server.removeAllBroadcasts()
        #expect(service.setWorkspaceDone(.init(workspaceID: subspaceID, done: true), device: device) == .updated)
        let done = try await delivered { $0.doneAt != nil }
        #expect(done.parentWorkspaceID == parentID)
        #expect(done.annotations.map(\.key) == ["github-pr"])
        let markedAt = try #require(store.state.workspacesByID[subspaceID]?.doneAt)

        // A retry keeps the original time and publishes nothing new.
        server.removeAllBroadcasts()
        #expect(service.setWorkspaceDone(.init(workspaceID: subspaceID, done: true), device: device) == .unchanged)
        #expect(store.state.workspacesByID[subspaceID]?.doneAt == markedAt)

        #expect(service.setWorkspaceDone(.init(workspaceID: subspaceID, done: false), device: device) == .updated)
        #expect(try await delivered { $0.doneAt == nil }.parentWorkspaceID == parentID)

        // A change of spawner alone republishes the list.
        server.removeAllBroadcasts()
        #expect(store.send(.setWorkspaceParent(
            workspaceID: subspaceID, parentWorkspaceID: parentID, spawningSessionID: "session-2")))
        _ = try await delivered { _ in true }

        // A mark set on the Mac reaches clients too, and leaves with the
        // nesting when the workspace moves to top level.
        server.removeAllBroadcasts()
        #expect(store.send(.setWorkspaceDone(workspaceID: subspaceID, doneAt: Date())))
        _ = try await delivered { $0.doneAt != nil }
        server.removeAllBroadcasts()
        #expect(store.send(.setWorkspaceParent(
            workspaceID: subspaceID, parentWorkspaceID: nil, spawningSessionID: nil)))
        let promoted = try await delivered { $0.parentWorkspaceID == nil }
        #expect(promoted.doneAt == nil)
    }

    @Test func remoteDoneRefusesALateRequestWhileWorkIsInProgress() {
        func result(
            done: Bool, isSubspace: Bool = true, isDone: Bool = false, busy: Bool = false, accepts: Bool = true,
            knows: Bool = true
        ) -> RemoteWorkspaceDoneResult {
            RemoteAccessService.workspaceDoneResult(
                requestedDone: done, isSubspace: isSubspace, isDone: isDone, hasWorkInProgress: busy,
                acceptsDoneMark: accepts, clientKnowsOpenPullRequestResult: knows)
        }
        #expect(result(done: true) == .updated)
        // An agent started new work after the tap; its turn cleared or will
        // clear the mark, and the late request must not restore it.
        #expect(result(done: true, busy: true) == .workInProgress)
        #expect(result(done: false, isDone: true, busy: true) == .updated)
        #expect(result(done: true, isDone: true, busy: true) == .unchanged)
        #expect(result(done: true, isSubspace: false) == .notSubspace)
        // A task with an open pull request finishes through Merge; clearing
        // a mark it already has stays allowed.
        #expect(result(done: true, accepts: false) == .hasOpenPullRequest)
        #expect(result(done: false, isDone: true, accepts: false) == .updated)
        #expect(result(done: true, isDone: true, accepts: false) == .unchanged)
        // A client that cannot decode that refusal gets one it can.
        #expect(result(done: true, accepts: false, knows: false) == .workInProgress)
        #expect(result(done: false, isDone: true, accepts: false, knows: false) == .updated)
    }

    /// The bug this guards: a phone's done checkbox finished a task in
    /// Ready for review whose pull request was still open, skipping the
    /// merge and To ship. Runs a real task, board, and remote service.
    @MainActor
    @Test func remoteDoneRefusesATaskWithAnOpenPullRequestAndTellsClientsToHideTheBox() async throws {
        let fixture = try TaskCoordinatorTests.Fixture()
        let gitHub = TaskBoardTests.FakeGitHub()
        let board = TaskBoardStore(
            coordinator: fixture.coordinator,
            store: fixture.store,
            sessionRuntimeStore: fixture.sessionRuntimeStore,
            pullRequests: PullRequestStateCache(runner: gitHub),
            refreshInterval: nil,
            releaseCheckInterval: nil
        )
        fixture.coordinator.board = board
        fixture.sessionRuntimeStore.taskCoordinator = fixture.coordinator
        let created = try await fixture.coordinator.create(TaskCreateRequest(
            text: "Fix the unread dot", workspaceID: fixture.workspaceID, agent: "codex", prompt: "Fix it."))
        await fixture.waitForSetup(created.id)
        let taskID = created.id
        let taskSpace = try #require(fixture.record(taskID)?.taskSpaceWorkspaceID)
        // The agent finished its turn and the user read it.
        let session = try #require(fixture.record(taskID)?.operation.agentLaunch?.sessionID)
        let panel = try #require(fixture.record(taskID)?.operation.taskSpace?.panelID)
        fixture.sessionRuntimeStore.updateStatus(
            sessionID: session, status: SessionStatus(kind: .ready, summary: "Ready"), at: Date().addingTimeInterval(1))
        _ = fixture.store.send(.markPanelNotificationsRead(workspaceID: taskSpace, panelID: panel))
        #expect(fixture.sessionRuntimeStore.workspaceStatuses(for: taskSpace).map(\.status.kind) == [.idle])
        let windowID = try #require(fixture.store.state.windows.first?.id)
        #expect(fixture.store.send(.createWorkspace(windowID: windowID, title: "plain", activate: false)))
        let plain = try #require(fixture.store.state.windows.first?.workspaceIDs.last)
        #expect(fixture.store.send(.setWorkspaceParent(
            workspaceID: plain, parentWorkspaceID: fixture.workspaceID, spawningSessionID: nil)))
        let pullRequestURL = "https://github.com/example/toastty/pull/124"
        for workspaceID in [taskSpace, plain] {
            #expect(fixture.store.send(.setWorkspaceAnnotation(
                workspaceID: workspaceID,
                key: "github-pr",
                annotation: WorkspaceAnnotation(text: "PR #124", url: pullRequestURL)
            )))
        }
        gitHub.answer(pullRequestURL, state: "OPEN")
        let link = try #require(WorkspacePullRequestLink(annotationURL: pullRequestURL))
        await board.pullRequests?.refresh(link).value

        let server = RemoteAccessGatewayServerSpy()
        let runtimeHome = "/tmp/toastty-remote-access-done-pr-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: runtimeHome) }
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: "/tmp/toastty-remote-access-test-home",
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome]
        )
        let service = RemoteAccessService(
            store: fixture.store,
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            sessionRuntimeStore: fixture.sessionRuntimeStore,
            terminalRuntimeRegistry: TerminalRuntimeRegistry(),
            runtimePaths: runtimePaths,
            port: 42_995,
            initiallyEnabled: false,
            gatewayServerFactory: { _ in server }
        )
        defer { service.setEnabled(false, persist: false) }
        service.setEnabled(true, persist: false)
        server.reportReady(port: 42_995)
        let device = RemoteDeviceRecord(name: "Phone", scopes: [.read, .send], createdAt: Date())
        func summary(_ workspaceID: UUID) throws -> RemoteWorkspaceSummary {
            try #require(service.facadeSessionList(at: Date()).workspaces.first { $0.id == workspaceID })
        }

        // The task finishes through Merge: the Mac refuses the mark and
        // tells clients to hide the box. A subspace without a task keeps it.
        let refused = service.setWorkspaceDone(
            .init(workspaceID: taskSpace, done: true, knowsOpenPullRequestResult: true), device: device)
        #expect(refused == .hasOpenPullRequest)
        // The v0.9.2 iPhone app shows the box anyway and cannot decode that
        // refusal. Its request gets the refusal it shipped with, so it says
        // the task can't be marked done, not that the connection failed.
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tests/RemoteProtocol/Fixtures/v1", isDirectory: true)
        var oldRequest = try ConversationEventCoding.makeDecoder().decode(
            RemoteWorkspaceDoneRequest.self,
            from: Data(contentsOf: fixtures.appendingPathComponent("workspace-done-request.json"))
        )
        oldRequest.workspaceID = taskSpace
        let oldResponse = try ConversationEventCoding.makeEncoder().encode(
            RemoteWorkspaceDoneResponse(result: service.setWorkspaceDone(oldRequest, device: device)))
        let releasedRefusal = try Data(contentsOf: fixtures.appendingPathComponent(
            "workspace-done-response-work_in_progress.json"))
        #expect(oldResponse == releasedRefusal)
        #expect(try JSONDecoder().decode(ReleasedWorkspaceDoneResponse.self, from: oldResponse).result == .workInProgress)
        // The new iPhone build ships before this Mac. The v0.9.2 Mac decodes
        // its request and ignores the key it does not know.
        let newRequest = try ConversationEventCoding.makeDecoder().decode(
            ReleasedWorkspaceDoneRequest.self,
            from: Data(contentsOf: fixtures.appendingPathComponent("workspace-done-request-knows-open-pull-request.json"))
        )
        #expect(newRequest.done && newRequest.protocolVersion == RemoteGatewayProtocol.version)
        #expect(fixture.store.state.workspacesByID[taskSpace]?.doneAt == nil)
        #expect(board.items().first { $0.id == .task(taskID) }?.stage.group != .done)
        #expect(try summary(taskSpace).acceptsDoneMark == false)
        #expect(try summary(plain).acceptsDoneMark)
        #expect(service.setWorkspaceDone(.init(workspaceID: plain, done: true), device: device) == .updated)

        // A mark the task already has can still be cleared.
        #expect(fixture.store.send(.setWorkspaceDone(workspaceID: taskSpace, doneAt: Date())))
        #expect(service.setWorkspaceDone(.init(workspaceID: taskSpace, done: false), device: device) == .updated)
        #expect(fixture.store.state.workspacesByID[taskSpace]?.doneAt == nil)

        // Once the pull request is closed without a merge, the box returns.
        // Only GitHub's answer changed, and clients still hear of it.
        try await Task.sleep(for: .milliseconds(300))
        server.removeAllBroadcasts()
        gitHub.answer(pullRequestURL, state: "CLOSED")
        await board.pullRequests?.refresh(link).value
        #expect(try summary(taskSpace).acceptsDoneMark)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline, server.sessionListSnapshots.last?
            .workspaces.first(where: { $0.id == taskSpace })?.acceptsDoneMark != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(server.sessionListSnapshots.last?.workspaces.first { $0.id == taskSpace }?.acceptsDoneMark == true)
        #expect(service.setWorkspaceDone(.init(workspaceID: taskSpace, done: true), device: device) == .updated)
        #expect(board.items().first { $0.id == .task(taskID) }?.stage == .done)
    }

    #if os(macOS)
    // Builds the quick entry panel's controller (AppKit).
    /// A phone reads the Mac's capabilities when it connects. The Mac makes
    /// the coordinator's controller at launch, not at the first Open
    /// Coordinator, so a phone that connects before the coordinator ever
    /// started is offered its sends and its chat's read point. Built as
    /// `ToasttyApp` builds it.
    @MainActor
    @Test func aCoordinatorThatNeverStartedIsStillOfferedToPhones() throws {
        let fixture = try TaskCoordinatorTests.Fixture()
        let board = TaskBoardStore(
            coordinator: fixture.coordinator,
            store: fixture.store,
            sessionRuntimeStore: fixture.sessionRuntimeStore,
            pullRequests: PullRequestStateCache(runner: TaskBoardTests.FakeGitHub()),
            refreshInterval: nil,
            releaseCheckInterval: nil
        )
        fixture.coordinator.board = board
        let controller = CoordinatorController(
            store: fixture.store,
            sessionRuntimeStore: fixture.sessionRuntimeStore,
            launcher: nil,
            directoryURL: fixture.root.appendingPathComponent("coordinator", isDirectory: true),
            configLoader: { TasksConfig() },
            deliverText: { _, _ in .unavailable },
            promptState: { _ in .unavailable }
        )
        fixture.coordinator.coordinatorController = controller
        let quickEntry = QuickEntryController(
            store: fixture.store,
            agentProfiles: { [unowned fixture] in fixture.launcher.launchProfileSummaries() },
            presetUsage: QuickEntryPresetUsage(runtimePaths: .resolve(homeDirectoryPath: fixture.root.path, environment: [:])),
            create: { _ in throw TaskError("not used") },
            configLoader: { TasksConfig() },
            stagingRootURL: fixture.root.appendingPathComponent("quick-entry", isDirectory: true),
            registersGlobalHotKey: false,
            frontmostApplication: { nil }
        )
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: fixture.root.path,
            environment: [ToasttyRuntimePaths.environmentKey: fixture.root.appendingPathComponent("runtime").path]
        )
        let server = RemoteAccessGatewayServerSpy()
        var capturedHandler: RemoteGatewayRequestHandler?
        let service = RemoteAccessService(
            store: fixture.store,
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            taskBoard: board,
            sessionRuntimeStore: fixture.sessionRuntimeStore,
            terminalRuntimeRegistry: TerminalRuntimeRegistry(),
            runtimePaths: runtimePaths,
            taskCoordinator: fixture.coordinator,
            quickEntryController: quickEntry,
            port: 42_994,
            initiallyEnabled: false,
            gatewayServerFactory: { handler in
                capturedHandler = handler
                return server
            }
        )
        defer { service.setEnabled(false, persist: false) }
        service.setEnabled(true, persist: false)
        server.reportReady(port: 42_994)
        let handler = try #require(capturedHandler)

        let hello = RemoteGatewayHTTPRequest(method: "GET", path: "/api/hello", headers: [:], body: Data())
        guard case .respond(let response) = handler.handle(hello, at: .now) else {
            Issue.record("The hello request got no response")
            return
        }
        let capabilities = try ConversationEventCoding.makeDecoder()
            .decode(RemoteGatewayHelloResponse.self, from: response.body).capabilities
        #expect(controller.location == nil, "The coordinator has never started")
        #expect(capabilities.contains(.coordinatorSend))
        #expect(capabilities.contains(.coordinatorChatRead))
        #expect(capabilities.contains(.taskCreate))
    }
    #endif

    @MainActor
    @Test func workspaceInventoryNamesSpawnersByListedConversationAndOnlyKnownPrimaryKeys() throws {
        var state = AppState.bootstrap()
        let parentID = try #require(state.selectedWorkspaceSelection()?.workspaceID)
        var subspace = WorkspaceState.bootstrap(title: "task")
        subspace.parentWorkspaceID = parentID
        subspace.spawningSessionID = "session-1"
        subspace.annotations = ["ticket": WorkspaceAnnotation(text: "TOAST-7")]
        subspace.primaryAnnotationKey = "ticket"
        state.workspacesByID[subspace.id] = subspace
        state.windows[0].workspaceIDs.append(subspace.id)
        let conversationID = RemoteConversationID()

        let named = RemoteAccessService.workspaceInventory(
            state: state, conversationIDsBySessionID: ["session-1": conversationID])
        let summary = try #require(named.first { $0.id == subspace.id })
        #expect(summary.parentWorkspaceID == parentID)
        #expect(summary.spawningConversationID == conversationID)
        #expect(summary.primaryAnnotationKey == "ticket")
        #expect(named.first { $0.id == parentID }?.parentWorkspaceID == nil)

        // A spawner the snapshot does not list is left out rather than sent
        // as an ID the client cannot open.
        let unlisted = RemoteAccessService.workspaceInventory(state: state)
        #expect(unlisted.first { $0.id == subspace.id }?.spawningConversationID == nil)

        // A link to a missing parent is not one the sidebar honors.
        state.workspacesByID[subspace.id]?.parentWorkspaceID = UUID()
        state.workspacesByID[subspace.id]?.doneAt = Date()
        let dangling = RemoteAccessService.workspaceInventory(state: state)
        let flat = try #require(dangling.first { $0.id == subspace.id })
        #expect(flat.parentWorkspaceID == nil)
        #expect(flat.doneAt == nil)
    }

    /// The phone shows the coordinator in its own tab, so the snapshot marks
    /// the coordinator's workspace, and only that one, and names the
    /// coordinator's own session while its agent runs. The mark leaves the
    /// wire when the coordinator closes.
    @MainActor
    @Test func workspaceInventoryMarksOnlyTheCoordinatorsWorkspace() throws {
        var state = AppState.bootstrap()
        let windowID = try #require(state.windows.first?.id)
        let projectID = try #require(state.selectedWorkspaceSelection()?.workspaceID)
        var subspace = WorkspaceState.bootstrap(title: "task")
        subspace.parentWorkspaceID = projectID
        state.workspacesByID[subspace.id] = subspace
        state.windows[0].workspaceIDs.append(subspace.id)
        let coordinatorID = UUID()
        let coordinatorPanelID = UUID()
        #expect(AppReducer.reduce(
            action: .createCoordinatorWorkspace(
                windowID: windowID, workspaceID: coordinatorID, panelID: coordinatorPanelID,
                terminalCWD: "/Users/tester/.toastty/coordinator"
            ),
            state: &state
        ))
        #expect(state.coordinator?.panelID == coordinatorPanelID)
        // The coordinator's agent and another agent in a project both run.
        let coordinatorConversation = RemoteConversationID()
        let live = [
            coordinatorPanelID: coordinatorConversation,
            try #require(state.workspacesByID[projectID]?.focusedPanelID): RemoteConversationID(),
        ]

        let summaries = RemoteAccessService.workspaceInventory(state: state, liveConversationIDsByPanelID: live)
        #expect(Set(summaries.map(\.id)) == [projectID, subspace.id, coordinatorID])
        #expect(summaries.filter(\.isCoordinator).map(\.id) == [coordinatorID])
        let coordinator = try #require(summaries.first { $0.id == coordinatorID })
        #expect(coordinator.parentWorkspaceID == nil)
        #expect(coordinator.coordinatorConversationID == coordinatorConversation)
        #expect(summaries.filter { $0.coordinatorConversationID != nil }.map(\.id) == [coordinatorID])
        // Without a running agent the coordinator has no session to name.
        #expect(RemoteAccessService.workspaceInventory(state: state)
            .first { $0.id == coordinatorID }?.coordinatorConversationID == nil)
        // Only the coordinator's workspace carries the field on the wire.
        for summary in summaries {
            let json = String(decoding: try ConversationEventCoding.makeEncoder().encode(summary), as: UTF8.self)
            #expect(json.contains(#""isCoordinator":true"#) == (summary.id == coordinatorID), "\(json)")
        }

        #expect(AppReducer.reduce(action: .closeWorkspace(workspaceID: coordinatorID), state: &state))
        #expect(RemoteAccessService.workspaceInventory(state: state).contains(where: \.isCoordinator) == false)
    }

    /// Waits for a broadcast session list whose annotations for the workspace
    /// satisfy `isExpected`.
    @MainActor
    private static func deliveredAnnotations(
        in workspaceID: UUID,
        from server: RemoteAccessGatewayServerSpy,
        where isExpected: ([RemoteWorkspaceAnnotation]) -> Bool
    ) async throws -> [RemoteWorkspaceAnnotation] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let annotations = server.sessionListSnapshots.last?
                .workspaces.first(where: { $0.id == workspaceID })?.annotations,
               isExpected(annotations) {
                return annotations
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("No session_list broadcast delivered the expected annotations")
        return []
    }

    @Test func readAcknowledgementAcceptsAuthoritativeEmptyAndRejectsStaleBoundaries() {
        let runID = RemoteProjectionRunID()
        let empty = RemoteConversationReadAcknowledgementRequest(
            conversationID: RemoteConversationID(),
            projectionRunID: runID,
            projectionGeneration: 2,
            observedThroughSequence: 0
        )
        let matching = RemoteConversationReadAcknowledgementRequest(
            conversationID: RemoteConversationID(),
            projectionRunID: runID,
            projectionGeneration: 2,
            observedThroughSequence: 8
        )

        #expect(RemoteAccessService.readAcknowledgementResult(
            request: empty,
            currentProjectionRunID: runID,
            currentProjectionGeneration: 2,
            currentLatestSequence: 0,
            isUnread: true
        ) == .acknowledged)
        #expect(RemoteAccessService.readAcknowledgementResult(
            request: matching,
            currentProjectionRunID: runID,
            currentProjectionGeneration: 2,
            currentLatestSequence: 0,
            isUnread: true
        ) == .staleBoundary)
        #expect(RemoteAccessService.readAcknowledgementResult(
            request: matching,
            currentProjectionRunID: RemoteProjectionRunID(),
            currentProjectionGeneration: 2,
            currentLatestSequence: 8,
            isUnread: true
        ) == .staleBoundary)
        #expect(RemoteAccessService.readAcknowledgementResult(
            request: matching,
            currentProjectionRunID: runID,
            currentProjectionGeneration: 3,
            currentLatestSequence: 8,
            isUnread: true
        ) == .staleBoundary)
        #expect(RemoteAccessService.readAcknowledgementResult(
            request: matching,
            currentProjectionRunID: runID,
            currentProjectionGeneration: 2,
            currentLatestSequence: 9,
            isUnread: true
        ) == .staleBoundary)
        #expect(RemoteAccessService.readAcknowledgementResult(
            request: matching,
            currentProjectionRunID: runID,
            currentProjectionGeneration: 2,
            currentLatestSequence: 7,
            isUnread: true
        ) == .staleBoundary)
    }

    @Test func readAcknowledgementIsIdempotentAfterCurrentBoundaryIsRead() {
        let runID = RemoteProjectionRunID()
        let request = RemoteConversationReadAcknowledgementRequest(
            conversationID: RemoteConversationID(),
            projectionRunID: runID,
            projectionGeneration: 2,
            observedThroughSequence: 8
        )

        #expect(RemoteAccessService.readAcknowledgementResult(
            request: request,
            currentProjectionRunID: runID,
            currentProjectionGeneration: 2,
            currentLatestSequence: 8,
            isUnread: true
        ) == .acknowledged)
        #expect(RemoteAccessService.readAcknowledgementResult(
            request: request,
            currentProjectionRunID: runID,
            currentProjectionGeneration: 2,
            currentLatestSequence: 8,
            isUnread: false
        ) == .alreadyRead)
    }

    @Test func desktopSessionStatusMapsToRemotePresentationStatusWithUnreadReadySemantics() {
        let cases: [(SessionStatusKind, RemoteSessionPresentationStatus)] = [
            (.idle, .idle),
            (.working, .working),
            (.needsApproval, .needsApproval),
            (.error, .error),
        ]

        for (desktop, remote) in cases {
            #expect(RemoteAccessService.remotePresentationStatus(
                for: desktop,
                isUnread: false
            ) == remote)
            #expect(RemoteAccessService.remotePresentationStatus(
                for: desktop,
                isUnread: true
            ) == remote)
        }
        #expect(RemoteAccessService.remotePresentationStatus(
            for: .ready,
            isUnread: true
        ) == .ready)
        #expect(RemoteAccessService.remotePresentationStatus(
            for: .ready,
            isUnread: false
        ) == .idle)
    }

    @MainActor
    @Test func waitingSessionSummaryTellsThePhoneWhatItWaitsOn() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .ready)
        defer { fixture.removeRuntimeFiles() }
        func summary() throws -> RemoteConversationSummary {
            try #require(fixture.service.facadeSessionList(at: fixture.confirmedAt).conversations.first {
                $0.conversationID == fixture.conversationID
            })
        }
        #expect(try summary().waiting == nil)

        #expect(fixture.sessionRuntimeStore.syncBackgroundActivities(
            sessionID: fixture.sessionID,
            kind: .subagent,
            entries: [
                SessionBackgroundActivity(
                    id: "agent-1",
                    kind: .subagent,
                    displayName: "reviewer",
                    command: "Check tests",
                    startedAt: fixture.confirmedAt,
                    lastUpdatedAt: fixture.confirmedAt
                ),
            ],
            pendingBackgroundTasks: [
                SessionPendingBackgroundTask(id: "shell-1", kind: .process, label: "shell", detail: "npm test"),
            ],
            at: fixture.confirmedAt
        ))
        let waitingSummary = try summary()
        // The phone keeps its working bucket and learns what the session waits on.
        #expect(waitingSummary.presentationStatus == .working)
        let waiting = try #require(waitingSummary.waiting)
        #expect(waiting.rowText(.full) == "1 sub-agent · 1 background process")
        #expect(waiting.items.map(\.label) == ["reviewer", "shell"])
        #expect(waiting.items.first?.startedAt == fixture.confirmedAt)

        #expect(fixture.sessionRuntimeStore.syncBackgroundActivities(
            sessionID: fixture.sessionID,
            kind: .subagent,
            entries: [],
            pendingBackgroundTasks: [],
            at: fixture.confirmedAt.addingTimeInterval(1)
        ))
        #expect(try summary().waiting == nil)
    }

    @Test func conversationWaitingSummaryIsBoundedAndTolerantOnTheWire() throws {
        let updatedAt = Date(timeIntervalSince1970: 1_788_696_000)
        let items = (0..<10).map { index in
            SessionWaitingSummary.Item(
                id: "shell-\(index)",
                kind: .process,
                label: "shell",
                detail: "npm test\n  -- part \(index)"
            )
        }
        let summary = RemoteConversationSummary(
            conversationID: RemoteConversationID(), provider: .claude, title: "Session",
            state: .working, inputAvailability: .unavailable(reason: .unknownProviderState),
            waiting: SessionWaitingSummary(items: items),
            latestSequence: 0, updatedAt: updatedAt
        )
        let waiting = try #require(summary.waiting)
        // The wire keeps every count but only the first items.
        #expect(waiting.processCount == 10)
        #expect(waiting.items.count == SessionWaitingSummary.maximumWireItemCount)
        #expect(waiting.items.first?.detail == "npm test -- part 0")

        let encoder = ConversationEventCoding.makeEncoder()
        let decoded = try ConversationEventCoding.makeDecoder().decode(
            RemoteConversationSummary.self, from: try encoder.encode(summary))
        #expect(decoded.waiting == waiting)

        // A kind from a newer host reads as a generic task instead of
        // failing the session list.
        let futureJSON = Data(#"{"taskCount":1,"items":[{"id":"x","kind":"future_kind","label":"MCP task"}]}"#.utf8)
        let future = try ConversationEventCoding.makeDecoder().decode(SessionWaitingSummary.self, from: futureJSON)
        #expect(future.items.first?.kind == .task)
        #expect(future.countsText(.full) == "1 background task")

        // A session that is not waiting leaves the JSON as older clients expect it.
        let quiet = RemoteConversationSummary(
            conversationID: RemoteConversationID(), provider: .claude, title: "Session",
            state: .ready, inputAvailability: .unavailable(reason: .unknownProviderState),
            waiting: SessionWaitingSummary(items: []),
            latestSequence: 0, updatedAt: updatedAt
        )
        #expect(quiet.waiting == nil)
        let json = try #require(String(data: try encoder.encode(quiet), encoding: .utf8))
        #expect(json.contains("waiting") == false)
    }

    @MainActor
    @Test func remoteFlagSetsAndClearsTheSessionsLaterFlagAndPublishesIt() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .ready)
        defer { fixture.removeRuntimeFiles() }
        let device = RemoteDeviceRecord(name: "Phone", scopes: [.read, .send], createdAt: fixture.confirmedAt)
        func summary() throws -> RemoteConversationSummary {
            try #require(fixture.service.facadeSessionList(at: fixture.confirmedAt).conversations.first {
                $0.conversationID == fixture.conversationID
            })
        }
        #expect(try summary().isFlaggedForLater == false)

        fixture.server.removeAllBroadcasts()
        #expect(fixture.service.setConversationFlag(
            .init(conversationID: fixture.conversationID, flagged: true), device: device) == .updated)
        #expect(fixture.sessionRuntimeStore.isLaterFlagged(sessionID: fixture.sessionID))
        #expect(try summary().isFlaggedForLater)
        #expect(fixture.server.sessionListSnapshots.last?.conversations.first {
            $0.conversationID == fixture.conversationID
        }?.isFlaggedForLater == true)

        #expect(fixture.service.setConversationFlag(
            .init(conversationID: fixture.conversationID, flagged: true), device: device) == .unchanged)
        #expect(fixture.service.setConversationFlag(
            .init(conversationID: fixture.conversationID, flagged: false), device: device) == .updated)
        #expect(try summary().isFlaggedForLater == false)
        #expect(fixture.service.setConversationFlag(
            .init(conversationID: RemoteConversationID(), flagged: true), device: device) == .conversationNotFound)

        // A session that just ended is refused even before the debounced
        // conversation map catches up.
        fixture.sessionRuntimeStore.setLaterFlag(sessionID: fixture.sessionID, isFlagged: true)
        fixture.sessionRuntimeStore.stopSession(sessionID: fixture.sessionID, at: fixture.confirmedAt.addingTimeInterval(1))
        #expect(fixture.service.setConversationFlag(
            .init(conversationID: fixture.conversationID, flagged: false), device: device) == .conversationNotFound)
    }

    @MainActor
    @Test func remoteCloseAsksForABusyAgentAndForTheWorkspaceThenPublishesTheClose() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .working, closesSessions: true)
        defer { fixture.removeRuntimeFiles() }
        let device = RemoteDeviceRecord(name: "Phone", scopes: [.read, .send], createdAt: fixture.confirmedAt)
        func close(stopIfBusy: Bool = false) -> RemoteConversationCloseResult {
            fixture.service.closeConversation(
                .init(conversationID: fixture.conversationID, stopIfBusy: stopIfBusy), device: device
            )
        }
        let workspaceID = try #require(fixture.store.state.workspaceSelection(containingPanelID: fixture.panelID)?.workspaceID)

        // The agent's tab is the workspace's only tab, so even permission to
        // stop the agent does not close the workspace.
        #expect(close(stopIfBusy: true) == .workspaceConfirmationRequired)
        #expect(fixture.store.state.workspaceSelection(containingPanelID: fixture.panelID) != nil)
        #expect(fixture.store.send(.createWorkspaceTab(workspaceID: workspaceID, seed: nil)))

        #expect(close() == .confirmationRequired)
        fixture.service.setSessionWriteEnabled(false, for: fixture.conversationID)
        #expect(close(stopIfBusy: true) == .sessionWritesDisabled)
        fixture.service.setSessionWriteEnabled(true, for: fixture.conversationID)
        #expect(fixture.store.state.workspaceSelection(containingPanelID: fixture.panelID) != nil)

        fixture.server.removeAllBroadcasts()
        #expect(close(stopIfBusy: true) == .closed)
        #expect(fixture.store.state.workspaceSelection(containingPanelID: fixture.panelID) == nil)
        #expect(fixture.service.facadeSessionList(at: fixture.confirmedAt).conversations.contains {
            $0.conversationID == fixture.conversationID
        } == false)
        #expect(fixture.server.sessionListSnapshots.last?.conversations.contains {
            $0.conversationID == fixture.conversationID
        } == false)
        #expect(close() == .conversationNotFound)
    }

    @MainActor
    @Test func remoteCloseWithWorkspacePermissionClosesTheOnlyTabsWorkspace() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .working, closesSessions: true)
        defer { fixture.removeRuntimeFiles() }
        let device = RemoteDeviceRecord(name: "Phone", scopes: [.read, .send], createdAt: fixture.confirmedAt)
        let workspaceID = try #require(fixture.store.state.workspaceSelection(containingPanelID: fixture.panelID)?.workspaceID)
        func close(stopIfBusy: Bool, confirming confirmedWorkspaceID: UUID? = nil) -> RemoteConversationCloseResult {
            fixture.service.closeConversation(
                .init(
                    conversationID: fixture.conversationID, stopIfBusy: stopIfBusy,
                    confirmedWorkspaceCloseID: confirmedWorkspaceID ?? workspaceID
                ),
                device: device
            )
        }

        // Consent names a workspace, and permission to close it does not
        // stop a working agent.
        #expect(close(stopIfBusy: true, confirming: UUID()) == .workspaceConfirmationRequired)
        #expect(close(stopIfBusy: false) == .confirmationRequired)
        #expect(fixture.store.state.workspacesByID[workspaceID] != nil)

        #expect(close(stopIfBusy: true) == .closed)
        #expect(fixture.store.state.workspacesByID[workspaceID] == nil)
        #expect(fixture.store.state.workspaceSelection(containingPanelID: fixture.panelID) == nil)
    }

    @Test func conversationSummaryCarriesTurnTimingAndOmitsAbsentMarks() throws {
        let startedAt = Date(timeIntervalSince1970: 1_788_696_000)
        let full = RemoteConversationSummary(
            conversationID: RemoteConversationID(), provider: .claude, title: "Session",
            state: .working, inputAvailability: .unavailable(reason: .unknownProviderState),
            isFlaggedForLater: true, turnStartedAt: startedAt, lastTurnDuration: 42,
            latestSequence: 0, updatedAt: startedAt
        )
        let encoder = ConversationEventCoding.makeEncoder()
        let decoded = try ConversationEventCoding.makeDecoder().decode(
            RemoteConversationSummary.self, from: try encoder.encode(full))
        #expect(decoded.isFlaggedForLater)
        #expect(decoded.turnStartedAt == startedAt)
        #expect(decoded.lastTurnDuration == 42)

        // Absent marks leave the JSON as older clients expect it.
        let quiet = RemoteConversationSummary(
            conversationID: RemoteConversationID(), provider: .claude, title: "Session",
            state: .ready, inputAvailability: .unavailable(reason: .unknownProviderState),
            lastTurnDuration: -1, latestSequence: 0, updatedAt: startedAt
        )
        let json = try #require(String(data: try encoder.encode(quiet), encoding: .utf8))
        #expect(json.contains("isFlaggedForLater") == false)
        #expect(json.contains("turnStartedAt") == false)
        #expect(json.contains("lastTurnDuration") == false)
    }

    @MainActor
    @Test func readAcknowledgementPublishesReadReadyConversationAsIdle() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .ready)
        defer { fixture.removeRuntimeFiles() }
        let workspaceID = try #require(fixture.summary.placement.workspaceID)

        #expect(fixture.store.send(.recordDesktopNotification(
            workspaceID: workspaceID,
            panelID: fixture.panelID
        )))
        let before = fixture.service.facadeSessionList(at: fixture.confirmedAt)
        let beforeSummary = try #require(before.conversations.first {
            $0.conversationID == fixture.conversationID
        })
        #expect(beforeSummary.presentationStatus == .ready)

        let result = fixture.service.acknowledgeConversationRead(
            RemoteConversationReadAcknowledgementRequest(
                conversationID: fixture.conversationID,
                projectionRunID: before.projectionRunID,
                projectionGeneration: beforeSummary.projectionGeneration,
                observedThroughSequence: beforeSummary.latestSequence
            ),
            device: RemoteDeviceRecord(
                name: "Test iPhone",
                scopes: [.read],
                createdAt: fixture.confirmedAt
            )
        )

        #expect(result == .acknowledged)
        #expect(fixture.summary.presentationStatus == .idle)
        #expect(fixture.server.sessionListSnapshots.last?.conversations.first {
            $0.conversationID == fixture.conversationID
        }?.presentationStatus == .idle)
    }

    @MainActor
    @Test func readReadyRestorableClaudeConversationProjectsIdleAfterRead() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .ready)
        defer { fixture.removeRuntimeFiles() }
        let workspaceID = try #require(fixture.summary.placement.workspaceID)

        #expect(fixture.store.send(.recordDesktopNotification(
            workspaceID: workspaceID,
            panelID: fixture.panelID
        )))
        fixture.sessionRuntimeStore.stopSession(
            sessionID: fixture.sessionID,
            at: fixture.confirmedAt.addingTimeInterval(1)
        )
        #expect(fixture.publishResumeRecord())
        #expect(fixture.summary.presentationStatus == .ready)

        #expect(fixture.store.send(.markPanelNotificationsRead(
            workspaceID: workspaceID,
            panelID: fixture.panelID
        )))

        #expect(fixture.summary.presentationStatus == .idle)
    }

    @MainActor
    @Test func restorableClaudeSessionsRemainVisibleAcrossWorkspaceTabSelection() throws {
        let workspaceID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let tabAID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let tabBID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let panelAID = UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")!
        let panelBID = UUID(uuidString: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")!
        let conversationA = RemoteConversationID(
            rawValue: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        )
        let conversationB = RemoteConversationID(
            rawValue: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        )
        let capturedAt = Date(timeIntervalSince1970: 1_787_500_000)
        let runtimeHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-remote-access-background-tabs-\(UUID().uuidString)")
        let transcriptA = runtimeHome.appendingPathComponent("claude-a.jsonl")
        let transcriptB = runtimeHome.appendingPathComponent("claude-b.jsonl")
        try FileManager.default.createDirectory(at: runtimeHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runtimeHome) }
        try #"{"type":"user","sessionId":"native-claude-a","uuid":"user-a","parentUuid":null,"isSidechain":false,"timestamp":"2026-08-24T12:00:00Z","message":{"role":"user","content":"Resume A"}}"#
            .write(to: transcriptA, atomically: true, encoding: .utf8)
        try #"{"type":"user","sessionId":"native-claude-b","uuid":"user-b","parentUuid":null,"isSidechain":false,"timestamp":"2026-08-24T12:00:00Z","message":{"role":"user","content":"Resume B"}}"#
            .write(to: transcriptB, atomically: true, encoding: .utf8)

        let resumeRecordA = ManagedAgentResumeRecord(
            agent: .claude,
            nativeSessionID: "native-claude-a",
            sessionFilePath: transcriptA.path,
            cwd: "/repo/a",
            capturedAt: capturedAt
        )
        let resumeRecordB = ManagedAgentResumeRecord(
            agent: .claude,
            nativeSessionID: "native-claude-b",
            sessionFilePath: transcriptB.path,
            cwd: "/repo/b",
            capturedAt: capturedAt.addingTimeInterval(1)
        )
        let tabA = WorkspaceTabState(
            id: tabAID,
            layoutTree: .slot(slotID: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!, panelID: panelAID),
            panels: [
                panelAID: .terminal(TerminalPanelState(
                    title: "Claude A",
                    shell: "zsh",
                    cwd: "/repo/a",
                    resumeRecord: resumeRecordA,
                    remoteConversationID: conversationA
                )),
            ],
            focusedPanelID: panelAID
        )
        let tabB = WorkspaceTabState(
            id: tabBID,
            layoutTree: .slot(slotID: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!, panelID: panelBID),
            panels: [
                panelBID: .terminal(TerminalPanelState(
                    title: "Claude B",
                    shell: "zsh",
                    cwd: "/repo/b",
                    resumeRecord: resumeRecordB,
                    remoteConversationID: conversationB
                )),
            ],
            focusedPanelID: panelBID
        )
        let workspace = WorkspaceState(
            id: workspaceID,
            title: "Claude Workspace",
            selectedTabID: tabAID,
            tabIDs: [tabAID, tabBID],
            tabsByID: [tabAID: tabA, tabBID: tabB]
        )
        let windowID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let state = AppState(
            windows: [WindowState(
                id: windowID,
                frame: CGRectCodable(x: 120, y: 120, width: 1280, height: 760),
                workspaceIDs: [workspaceID],
                selectedWorkspaceID: workspaceID
            )],
            workspacesByID: [workspaceID: workspace],
            selectedWindowID: windowID
        )
        let store = AppStore(state: state, persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        let terminalRuntimeRegistry = TerminalRuntimeRegistry()
        let server = RemoteAccessGatewayServerSpy()
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: runtimeHome.path,
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome.path]
        )
        let service = RemoteAccessService(
            store: store,
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            sessionRuntimeStore: sessionRuntimeStore,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            runtimePaths: runtimePaths,
            port: 42_996,
            initiallyEnabled: false,
            gatewayServerFactory: { _ in server }
        )
        defer { service.setEnabled(false, persist: false) }

        service.setEnabled(true, persist: false)
        server.reportReady(port: 42_996)

        let initialSnapshot = service.facadeSessionList(at: capturedAt)
        #expect(store.state.workspacesByID[workspaceID]?.selectedTabID == tabAID)
        #expect(initialSnapshot.conversations.count == 2)
        #expect(Set(initialSnapshot.conversations.map(\.conversationID)) == Set([conversationA, conversationB]))

        #expect(store.send(.selectWorkspaceTab(workspaceID: workspaceID, tabID: tabBID)))
        let afterSelectionSnapshot = service.facadeSessionList(at: capturedAt.addingTimeInterval(2))
        #expect(store.state.workspacesByID[workspaceID]?.selectedTabID == tabBID)
        #expect(afterSelectionSnapshot.conversations.count == 2)
        #expect(Set(afterSelectionSnapshot.conversations.map(\.conversationID)) == Set([conversationA, conversationB]))
    }

    @MainActor
    @Test func scratchpadAssociationsRequireExactLiveSessionAndMatchingSummary() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude)
        defer { fixture.removeRuntimeFiles() }
        var state = fixture.store.state
        let summary = fixture.summary
        let workspaceID = try #require(summary.placement.workspaceID)
        let tabID = try #require(state.workspacesByID[workspaceID]?.selectedTabID)
        let link = ScratchpadSessionLink(
            sessionID: fixture.sessionID, agent: .claude,
            sourcePanelID: UUID(), sourceWorkspaceID: UUID())
        let firstID = UUID()
        let secondID = UUID()
        let standaloneID = UUID()
        for panelID in [firstID, secondID, standaloneID] {
            let documentID = UUID()
            state.workspacesByID[workspaceID]?.tabsByID[tabID]?.rightAuxPanel.appendTab(
                .init(
                    id: UUID(), identity: .scratchpad(id: documentID), panelID: panelID,
                    panelState: .web(.init(
                        definition: .scratchpad,
                        scratchpad: .init(documentID: documentID,
                            sessionLink: panelID == standaloneID ? nil : link, revision: 1)))))
        }
        var registry = fixture.sessionRuntimeStore.sessionRegistry
        let associations = RemoteAccessService.scratchpadConversationAssociations(
            state: state, registry: registry, conversations: [summary])
        #expect(associations == [firstID: fixture.conversationID, secondID: fixture.conversationID])
        let inventory = RemoteAccessService.workspaceInventory(state: state, associations: associations)
        #expect(inventory.flatMap(\.panels).filter { $0.associatedConversationID == fixture.conversationID }.count == 2)
        #expect(RemoteAccessService.scratchpadConversationAssociations(
            state: state, registry: registry, conversations: []).isEmpty)
        var staleSummary = summary
        staleSummary.conversationID = RemoteConversationID()
        #expect(RemoteAccessService.scratchpadConversationAssociations(
            state: state, registry: registry, conversations: [staleSummary]).isEmpty)
        for summaries in [[summary, staleSummary], [staleSummary, summary]] {
            #expect(RemoteAccessService.scratchpadConversationAssociations(
                state: state, registry: registry, conversations: summaries) == associations)
        }
        var wrongProvider = summary
        wrongProvider.provider = .codex
        #expect(RemoteAccessService.scratchpadConversationAssociations(
            state: state, registry: registry, conversations: [wrongProvider]).isEmpty)
        registry.stopSession(sessionID: fixture.sessionID, at: .now)
        #expect(RemoteAccessService.scratchpadConversationAssociations(
            state: state, registry: registry, conversations: [summary]).isEmpty)
        registry.startSession(
            sessionID: "replacement", agent: .claude, panelID: fixture.panelID,
            windowID: UUID(), workspaceID: workspaceID, cwd: nil, repoRoot: nil, at: .now)
        #expect(RemoteAccessService.scratchpadConversationAssociations(
            state: state, registry: registry, conversations: [summary]).isEmpty)
    }

    @MainActor
    @Test func scratchpadLinkOnlyChangeBroadcastsAssociationWithoutRevisionChange() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude)
        defer { fixture.removeRuntimeFiles() }
        let workspaceID = try #require(fixture.summary.placement.workspaceID)
        let documentID = UUID()
        let scratchpad = ScratchpadState(documentID: documentID, revision: 1)
        #expect(fixture.store.send(.createWebPanel(
            workspaceID: workspaceID,
            panel: .init(definition: .scratchpad, scratchpad: scratchpad), placement: .rightPanel)))
        let panelID = try #require(fixture.service.facadeSessionList(at: .now).workspaces
            .flatMap(\.panels).first { $0.kind == "scratchpad" }?.panelID)
        await SessionRuntimeStoreTestSupport.waitUntil {
            fixture.server.sessionListSnapshots.last?.workspaces.flatMap(\.panels)
                .contains { $0.panelID == panelID } == true
        }
        fixture.server.removeAllBroadcasts()
        var linked = scratchpad
        linked.sessionLink = .init(
            sessionID: fixture.sessionID, agent: .claude,
            sourcePanelID: fixture.panelID, sourceWorkspaceID: workspaceID)
        #expect(fixture.store.send(.updateScratchpadPanelState(
            panelID: panelID, scratchpad: linked, title: nil)))
        await SessionRuntimeStoreTestSupport.waitUntil {
            fixture.server.sessionListSnapshots.last?.workspaces.flatMap(\.panels)
                .first { $0.panelID == panelID }?.associatedConversationID == fixture.conversationID
        }
        let panel = try #require(fixture.server.sessionListSnapshots.last?.workspaces.flatMap(\.panels)
            .first { $0.panelID == panelID })
        #expect(panel.associatedConversationID == fixture.conversationID)
        #expect(panel.revision == 1)
    }

    @MainActor
    @Test func desktopReadTransitionSchedulesFreshIdleSessionList() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .ready)
        defer { fixture.removeRuntimeFiles() }
        let workspaceID = try #require(fixture.summary.placement.workspaceID)

        #expect(fixture.store.send(.recordDesktopNotification(
            workspaceID: workspaceID,
            panelID: fixture.panelID
        )))
        fixture.server.removeAllBroadcasts()
        #expect(fixture.store.send(.markPanelNotificationsRead(
            workspaceID: workspaceID,
            panelID: fixture.panelID
        )))

        await SessionRuntimeStoreTestSupport.waitUntil {
            fixture.server.sessionListSnapshots.last?.conversations.first {
                $0.conversationID == fixture.conversationID
            }?.presentationStatus == .idle
        }
        #expect(fixture.server.sessionListSnapshots.count == 1)
    }

    @MainActor
    @Test func desktopUnreadTransitionSchedulesFreshReadySessionList() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .ready)
        defer { fixture.removeRuntimeFiles() }
        let workspaceID = try #require(fixture.summary.placement.workspaceID)

        #expect(fixture.summary.presentationStatus == .idle)
        fixture.server.removeAllBroadcasts()
        #expect(fixture.store.send(.recordDesktopNotification(
            workspaceID: workspaceID,
            panelID: fixture.panelID
        )))

        await SessionRuntimeStoreTestSupport.waitUntil {
            fixture.server.sessionListSnapshots.last?.conversations.first {
                $0.conversationID == fixture.conversationID
            }?.presentationStatus == .ready
        }
        #expect(fixture.server.sessionListSnapshots.count == 1)
    }

    @Test func desktopSessionDetailProjectsThroughSharedWireNormalization() {
        #expect(RemoteAccessService.remoteStatusDetail(from: nil) == nil)
        #expect(RemoteAccessService.remoteStatusDetail(from: " \n ") == nil)
        #expect(RemoteAccessService.remoteStatusDetail(
            from: "  Indexing\u{0000} workspace\u{202E}  "
        ) == "Indexing workspace")

        let grapheme = "👩🏽‍💻"
        let projected = RemoteAccessService.remoteStatusDetail(
            from: String(
                repeating: grapheme,
                count: RemoteConversationSummary.maximumStatusDetailLength + 1
            )
        )
        #expect(projected?.count == RemoteConversationSummary.maximumStatusDetailLength)
        #expect(projected == String(
            repeating: grapheme,
            count: RemoteConversationSummary.maximumStatusDetailLength
        ))
    }

    @Test func transcriptReplacementExpiresPendingSendBeforeIdenticalHistoryReplay() throws {
        let conversationID = RemoteConversationID()
        let unaffectedConversationID = RemoteConversationID()
        let pendingText = "Please run the focused tests."
        var correlator = RemotePendingSendCorrelator()
        correlator.record(RemoteMessageSendRequest(
            conversationID: conversationID,
            clientRequestID: "new-request",
            expectedInputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
            text: pendingText
        ))
        correlator.record(RemoteMessageSendRequest(
            conversationID: unaffectedConversationID,
            clientRequestID: "unaffected-request",
            expectedInputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
            text: pendingText
        ))

        // `.fileReplaced` replays the transcript from byte zero. The service
        // invokes this expiration before it starts the replacement tailer.
        correlator.discard(for: conversationID)
        let replayed = correlator.stamp(
            [Self.userObservation(text: pendingText, fingerprint: "historical")],
            for: conversationID
        )
        let replayedPayload = try #require(Self.userPayload(from: replayed[0]))

        #expect(replayedPayload.origin == .unknown)
        #expect(replayedPayload.clientRequestID == nil)

        // Expiration is conversation-scoped, not a global correlation reset.
        let unaffected = correlator.stamp(
            [Self.userObservation(text: pendingText, fingerprint: "current")],
            for: unaffectedConversationID
        )
        let unaffectedPayload = try #require(Self.userPayload(from: unaffected[0]))
        #expect(unaffectedPayload.origin == .remote)
        #expect(unaffectedPayload.clientRequestID == "unaffected-request")
        #expect(unaffectedPayload.text == pendingText)
    }

    @MainActor
    @Test func claudeHistoryCannotConsumeTheFirstSendAfterResume() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .ready)
        defer { fixture.removeRuntimeFiles() }
        let wake = "[Toastty] Wake: test digest\n- Scheduled check"
        let path = URL(filePath: fixture.resumeRecord.sessionFilePath)
        let beforeLaunch = fixture.confirmedAt.addingTimeInterval(-60)
        var transcript = try Self.claudeUserLine("Old prompt", id: "old-other", at: beforeLaunch)
        transcript.append(try Self.claudeUserLine(wake, id: "old-identical", at: beforeLaunch))
        try transcript.write(to: path)

        let subscription = fixture.service.subscribeToConversation(inPanel: fixture.panelID)
        defer { subscription.cancel() }
        try #require(fixture.confirmCurrentLaunchBinding())
        try #require(subscription.isReadingInitialTranscript)
        guard case .openPrompt(let epoch)? = subscription.snapshot(at: .now)?.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt during replay")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { _, _, _, _ in true }
        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "wake-after-resume",
            expectedInputEpoch: epoch, text: wake
        )
        try #require(subscription.send(request, byUser: false) == .accepted(epoch: epoch))
        let wrapped = "<pasted_content id=\"abcd\">\n\(wake)\n</pasted_content id=\"abcd\">"
        let handle = try FileHandle(forWritingTo: path)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Self.claudeUserLine(wrapped, id: "new-wake"))

        try await Self.waitForReceipt(request.clientRequestID, mode: nil, in: fixture)
        guard case .page(let page) = subscription.events(before: nil, limit: 20) else {
            Issue.record("Expected replayed Claude transcript")
            return
        }
        let messages = page.events.compactMap { event -> ConversationUserMessagePayload? in
            guard case .userMessage(let payload) = event.payload else { return nil }
            return payload
        }
        #expect(messages.map(\.text) == ["Old prompt", wake, wake])
        #expect(messages.map(\.clientRequestID) == [nil, nil, request.clientRequestID])
    }

    @Test func pendingSendCorrelationRemainsFIFOAndExpiresOldestMismatch() throws {
        let conversationID = RemoteConversationID()
        var correlator = RemotePendingSendCorrelator()
        correlator.record(Self.request(
            conversationID: conversationID,
            clientRequestID: "first-request",
            text: "first text"
        ))
        correlator.record(Self.request(
            conversationID: conversationID,
            clientRequestID: "second-request",
            text: "second text"
        ))

        let firstObservation = correlator.stamp(
            [Self.userObservation(text: "second text", fingerprint: "first-observation")],
            for: conversationID
        )
        let firstPayload = try #require(Self.userPayload(from: firstObservation[0]))
        #expect(firstPayload.origin == .unknown)
        #expect(firstPayload.clientRequestID == nil)

        let secondObservation = correlator.stamp(
            [Self.userObservation(text: "second text", fingerprint: "second-observation")],
            for: conversationID
        )
        let secondPayload = try #require(Self.userPayload(from: secondObservation[0]))
        #expect(secondPayload.origin == .remote)
        #expect(secondPayload.clientRequestID == "second-request")
    }

    @Test func pendingSendCorrelationRetainsOnlyNewestThirtyTwoRequests() throws {
        let conversationID = RemoteConversationID()
        var correlator = RemotePendingSendCorrelator()
        for index in 1...33 {
            correlator.record(Self.request(
                conversationID: conversationID,
                clientRequestID: "request-\(index)",
                text: "text \(index)"
            ))
        }

        let observation = correlator.stamp(
            [Self.userObservation(text: "text 2", fingerprint: "oldest-retained")],
            for: conversationID
        )
        let payload = try #require(Self.userPayload(from: observation[0]))
        #expect(payload.origin == .remote)
        #expect(payload.clientRequestID == "request-2")
    }

    @Test func finalPendingConsumptionRemovesConversationTrackingForMatchAndMismatch() {
        let matchingConversationID = RemoteConversationID()
        let mismatchingConversationID = RemoteConversationID()
        var correlator = RemotePendingSendCorrelator()
        correlator.record(Self.request(
            conversationID: matchingConversationID,
            clientRequestID: "matching-request",
            text: "matching text"
        ))
        correlator.record(Self.request(
            conversationID: mismatchingConversationID,
            clientRequestID: "mismatching-request",
            text: "expected text"
        ))

        _ = correlator.stamp(
            [Self.userObservation(text: "matching text", fingerprint: "match")],
            for: matchingConversationID
        )
        #expect(correlator.conversationIDs == Set([mismatchingConversationID]))

        _ = correlator.stamp(
            [Self.userObservation(text: "different text", fingerprint: "mismatch")],
            for: mismatchingConversationID
        )
        #expect(correlator.conversationIDs.isEmpty)
    }

    /// A send past its deadline may still be recorded later, but its echo
    /// must never cost a newer live send its confirmation.
    @Test(arguments: [
        // Late echoes confirm the expired sends; the live send follows.
        (["first held", "second held", "next text"], ["first-held", "second-held", "next-request"]),
        (["second held", "first held", "next text"], ["second-held", "first-held", "next-request"]),
        // The live send's echo can come first without consuming them.
        (["next text", "first held"], ["next-request", "first-held"]),
        // A message that matches nothing consumes no live send and ends the
        // expired sends' chance to confirm.
        (["first held, altered", "next text", "first held"], [nil, "next-request", nil]),
    ])
    func expiredSendsNeverCostALiveSendItsConfirmation(
        messages: [String],
        expectedRequestIDs: [String?]
    ) throws {
        let conversationID = RemoteConversationID()
        var correlator = RemotePendingSendCorrelator()
        for (requestID, text) in [("first-held", "first held"), ("second-held", "second held"), ("next-request", "next text")] {
            correlator.record(Self.request(conversationID: conversationID, clientRequestID: requestID, text: text))
        }
        correlator.expire(clientRequestID: "first-held", for: conversationID)
        correlator.expire(clientRequestID: "second-held", for: conversationID)

        let requestIDs = try messages.enumerated().map { index, text in
            let stamped = correlator.stamp(
                [Self.userObservation(text: text, fingerprint: "message-\(index)")],
                for: conversationID
            )
            return try #require(Self.userPayload(from: stamped[0])).clientRequestID
        }
        #expect(requestIDs == expectedRequestIDs)
    }

    @MainActor
    @Test func persistedResumeRecordStaysLockedUntilCurrentLaunchOwnershipIsConfirmed() throws {
        let fixture = try RemoteBootstrapFixture()
        defer { fixture.removeRuntimeFiles() }

        #expect(fixture.summary.inputAvailability ==
            .unavailable(reason: .unknownProviderState))

        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected current-launch Codex ownership to open the resumed prompt")
            return
        }
        #expect(epoch.counter == 1)

        // Re-publishing the same ownership fact must not mint a second epoch.
        #expect(fixture.publishResumeRecord(
            capturedAt: fixture.confirmedAt.addingTimeInterval(1)
        ))
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: epoch))
    }

    /// Keys that reached the terminal before the agent's start report
    /// answered a question of that start, or they wait in the agent's
    /// prompt. The prompt then opens as a Mac draft: no send can use it
    /// before a release.
    @MainActor
    @Test func localInputBeforeCurrentLaunchConfirmationOpensThePromptAsAMacDraft() throws {
        let fixture = try RemoteBootstrapFixture()
        defer { fixture.removeRuntimeFiles() }

        fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID)
        // Before the start report there is no prompt at all.
        #expect(fixture.summary.inputAvailability ==
            .unavailable(reason: .unknownProviderState))
        #expect(fixture.confirmCurrentLaunchBinding())

        guard case .localDraft = fixture.summary.inputAvailability else {
            Issue.record("Expected a Mac draft, got \(fixture.summary.inputAvailability)")
            return
        }
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)

        // A key right after the start report, before the service looked at
        // the session again, gives the same draft.
        let lateKeyFixture = try RemoteBootstrapFixture()
        defer { lateKeyFixture.removeRuntimeFiles() }
        #expect(lateKeyFixture.confirmCurrentLaunchBinding())
        lateKeyFixture.terminalRuntimeRegistry.handleLocalInput(for: lateKeyFixture.panelID)
        guard case .localDraft = lateKeyFixture.summary.inputAvailability else {
            Issue.record("Expected a Mac draft, got \(lateKeyFixture.summary.inputAvailability)")
            return
        }

        // An agent that works at its start report has no prompt to open,
        // with or without keys.
        let workingFixture = try RemoteBootstrapFixture(statusKind: .working)
        defer { workingFixture.removeRuntimeFiles() }
        workingFixture.terminalRuntimeRegistry.handleLocalInput(for: workingFixture.panelID)
        #expect(workingFixture.confirmCurrentLaunchBinding())
        #expect(workingFixture.summary.inputAvailability ==
            .unavailable(reason: .unknownProviderState))
    }

    @MainActor
    @Test func currentLaunchConfirmationBootstrapsEveryReadyManagedProviderButNotWorking() throws {
        let workingFixture = try RemoteBootstrapFixture(statusKind: .working)
        defer { workingFixture.removeRuntimeFiles() }
        #expect(workingFixture.confirmCurrentLaunchBinding())
        #expect(workingFixture.summary.inputAvailability ==
            .unavailable(reason: .unknownProviderState))

        for provider in [AgentKind.claude, .opencode, .mimocode, .pi] {
            let fixture = try RemoteBootstrapFixture(agent: provider)
            defer { fixture.removeRuntimeFiles() }
            #expect(fixture.confirmCurrentLaunchBinding(), "\(provider.rawValue)")
            guard case .openPrompt = fixture.summary.inputAvailability else {
                Issue.record("Expected current-launch \(provider.rawValue) prompt")
                continue
            }
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func terminalResumeWaitsForTheFirstClaudePromptAndRechecksLocalInput(typesDraft: Bool) async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, claudePromptStabilizationDelay: .milliseconds(40))
        defer { fixture.removeRuntimeFiles() }
        fixture.sessionRuntimeStore.markFirstPromptForResumeStabilization(sessionID: fixture.sessionID)

        try #require(fixture.confirmCurrentLaunchBinding())
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .unknownProviderState))
        if typesDraft {
            fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID)
        }

        let settled = try await Self.waitForSummary(fixture) {
            if case .localDraft = $0.inputAvailability { return typesDraft }
            return $0.inputAvailability.allowsRemoteSend
        }
        if typesDraft {
            guard case .localDraft = settled.inputAvailability else {
                Issue.record("Expected terminal input during the wait to be protected as a draft")
                return
            }
        }
        #expect(settled.inputAvailability.allowsRemoteSend == !typesDraft)
        #expect(fixture.sessionRuntimeStore.awaitsResumePromptStabilization(sessionID: fixture.sessionID) == false)
    }

    @MainActor
    @Test func aClaudeResumeThatExitsDuringTheWaitDoesNotOpenItsPrompt() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, claudePromptStabilizationDelay: .milliseconds(40))
        defer { fixture.removeRuntimeFiles() }
        fixture.sessionRuntimeStore.markFirstPromptForResumeStabilization(sessionID: fixture.sessionID)
        try #require(fixture.confirmCurrentLaunchBinding())
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .unknownProviderState))

        fixture.sessionRuntimeStore.stopSession(sessionID: fixture.sessionID, at: .now)
        let ended = try await Self.waitForSummary(fixture) { $0.state == .offline }
        #expect(ended.inputAvailability == .unavailable(reason: .offline))
        #expect(fixture.sessionRuntimeStore.awaitsResumePromptStabilization(sessionID: fixture.sessionID) == false)
    }

    /// Remote clients title a conversation the way the sidebar names its row,
    /// so a provider's generated name replaces the panel label.
    @MainActor
    @Test func providerSessionNameTitlesTheRemoteConversation() throws {
        let fixture = try RemoteBootstrapFixture(agent: .opencode)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        let panelLabelTitle = fixture.summary.title

        #expect(fixture.sessionRuntimeStore.applyReportedProviderSessionName(
            sessionID: fixture.sessionID,
            agent: .opencode,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            name: "Build system explanation"
        ))

        #expect(panelLabelTitle != "Build system explanation")
        #expect(fixture.summary.title == "Build system explanation")

        // The coordinator's session is always "Coordinator", also when its
        // terminal becomes the coordinator's after the agent started there,
        // as on a restart into a new terminal.
        let workspaceID = try #require(fixture.store.state.workspaceSelection(containingPanelID: fixture.panelID)?.workspaceID)
        fixture.sessionRuntimeStore.bind(store: fixture.store)
        defer { fixture.sessionRuntimeStore.unbind() }
        #expect(fixture.summary.title == "Build system explanation")
        #expect(fixture.store.send(.restoreCoordinatorWorkspace(workspaceID: workspaceID, panelID: fixture.panelID)))
        #expect(fixture.summary.title == AppState.coordinatorWorkspaceTitle)

        // A terminal moved out of the coordinator's workspace is no longer
        // the coordinator's, and its session gets its own name back.
        let windowID = try #require(fixture.store.state.windows.first?.id)
        #expect(fixture.store.send(.createWorkspace(windowID: windowID, title: "Other", activate: false)))
        let otherID = try #require(fixture.store.state.windows.first?.workspaceIDs.first { $0 != workspaceID })
        #expect(fixture.store.send(.movePanelToWorkspace(panelID: fixture.panelID, targetWorkspaceID: otherID, targetSlotID: nil)))
        #expect(fixture.store.state.coordinator?.panelID != fixture.panelID)
        #expect(fixture.summary.title == "Build system explanation")
    }

    /// The user answered a question of the agent's start in the terminal,
    /// such as a folder-trust question, before the agent reported its
    /// session. The prompt opens as a Mac draft. A send is refused, a release
    /// that names an older draft epoch is refused, the current release opens
    /// the prompt for one send, and a key after a release locks it again.
    @MainActor
    @Test(arguments: [AgentKind.claude, .codex])
    func aDraftFromKeysBeforeTheStartReportIsReleasedForOneSend(agent: AgentKind) throws {
        let fixture = try RemoteBootstrapFixture(agent: agent)
        defer { fixture.removeRuntimeFiles() }
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            delivered.append(text)
            return true
        }
        let device = RemoteDeviceRecord(name: "Test iPhone", scopes: [.read, .send], createdAt: fixture.confirmedAt)
        func release(_ epoch: RemoteInputEpoch) -> RemoteConversationLocalDraftReleaseResult {
            fixture.service.performLocalDraftRelease(
                RemoteConversationLocalDraftReleaseRequest(conversationID: fixture.conversationID, expectedDraftEpoch: epoch),
                device: device
            )
        }
        func send(_ id: String, _ text: String, at epoch: RemoteInputEpoch) -> RemoteMessageSendResult {
            fixture.service.performRemoteSend(RemoteMessageSendRequest(
                conversationID: fixture.conversationID,
                clientRequestID: id,
                expectedInputEpoch: epoch,
                text: text
            ), device: device)
        }
        func draft() throws -> RemoteInputEpoch {
            guard case .localDraft(let epoch) = fixture.summary.inputAvailability else {
                Issue.record("Expected a Mac draft, got \(fixture.summary.inputAvailability)")
                throw LocalConversationFixtureError.timedOut
            }
            return epoch
        }

        fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID)
        #expect(fixture.confirmCurrentLaunchBinding())
        let seen = try draft()
        // Nothing is typed into a draft.
        #expect(send("into-the-draft", "Too early", at: seen).isAccepted == false)
        #expect(delivered.isEmpty)

        // Another key: a release that names the draft seen before it is refused.
        fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID)
        let current = try draft()
        #expect(current != seen)
        #expect(release(seen) == .rejected(reason: .draftChanged))
        #expect(delivered.isEmpty)

        // The current release opens the prompt. A second one has no draft.
        #expect(release(current) == .released)
        guard case .openPrompt(let prompt) = fixture.summary.inputAvailability else {
            Issue.record("Expected the released prompt, got \(fixture.summary.inputAvailability)")
            return
        }
        #expect(release(current) == .rejected(reason: .noLocalDraft))

        // A key after the release locks the prompt again, under a new epoch.
        fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID)
        let again = try draft()
        #expect(again != current)
        #expect(send("into-the-new-draft", "Still too early", at: prompt).isAccepted == false)
        #expect(delivered.isEmpty)
        #expect(release(current) == .rejected(reason: .draftChanged))
        #expect(release(again) == .released)
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: prompt))

        // The released prompt takes one send.
        #expect(send("after-release", "Carry on", at: prompt) == .accepted(epoch: prompt))
        #expect(delivered == ["Carry on"])
        #expect(send("second", "And more", at: prompt).isAccepted == false)
        #expect(delivered == ["Carry on"])
    }

    /// The user typed on the Mac, cleared it, and released the lock from the
    /// phone. Clients learn each newer draft epoch, a release naming an older
    /// one is refused, and the released prompt accepts one send.
    @MainActor
    @Test(arguments: [AgentKind.claude, .codex], [false, true])
    func releasedMacDraftReopensTheBootstrappedPromptForASend(
        agent: AgentKind, exerciseLaterKeys: Bool
    ) async throws {
        let fixture = try RemoteBootstrapFixture(agent: agent, localDraftEpochBroadcastInterval: .milliseconds(20))
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let prompt) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed agent prompt")
            return
        }
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            delivered.append(text)
            return true
        }
        let device = RemoteDeviceRecord(name: "Test iPhone", scopes: [.read, .send], createdAt: fixture.confirmedAt)
        func release(_ epoch: RemoteInputEpoch) -> RemoteConversationLocalDraftReleaseResult {
            fixture.service.performLocalDraftRelease(
                RemoteConversationLocalDraftReleaseRequest(conversationID: fixture.conversationID, expectedDraftEpoch: epoch),
                device: device
            )
        }

        fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID)
        guard case .localDraft(let seen) = fixture.summary.inputAvailability else {
            Issue.record("Expected a Mac draft")
            return
        }
        #expect(release(prompt) == .rejected(reason: .draftChanged))

        // A second keystroke clears the draft; clients get its epoch shortly.
        let broadcastsBefore = fixture.server.sessionListSnapshots.count
        fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID)
        guard case .localDraft(let current) = fixture.summary.inputAvailability, current != seen else {
            Issue.record("Expected the keystroke to advance the draft epoch")
            return
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(fixture.server.sessionListSnapshots.dropFirst(broadcastsBefore).contains { snapshot in
            snapshot.conversations.contains {
                $0.conversationID == fixture.conversationID && $0.inputAvailability == .localDraft(epoch: current)
            }
        })

        #expect(release(seen) == .rejected(reason: .draftChanged))
        #expect(delivered.isEmpty)
        #expect(release(current) == .released)
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: prompt))
        #expect(release(current) == .rejected(reason: .noLocalDraft))

        #if TOASTTY_HAS_GHOSTTY_KIT
        let host = TerminalHostView()
        host.ghosttySurfaceHooks = .init(
            setFocus: { _, _ in }, setOcclusion: { _, _ in }, refresh: { _ in },
            keyTranslationMods: { _, mods in mods }, sendKey: { _, _ in true },
            keyIsBinding: { _, _ in false }, setPreedit: { _, _, _ in }
        )
        host.setGhosttySurface(UnsafeMutableRawPointer(bitPattern: 0x1251))
        host.handleLocalInput = { kind in
            fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID, kind: kind)
        }
        host.handleLocalInterruptKey = { kind in
            fixture.terminalRuntimeRegistry.handleLocalInterruptKey(for: fixture.panelID, kind: kind)
        }
        func pressC(_ modifiers: NSEvent.ModifierFlags) throws {
            host.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: 0, context: nil, characters: "c", charactersIgnoringModifiers: "c",
                isARepeat: false, keyCode: 8
            )))
        }
        // Clearing an already empty composer must not recreate a released lock.
        try pressC(.control)
        try await Task.sleep(for: .milliseconds(200))
        if agent != .claude {
            // Other CLIs can exit on the first Ctrl+C. Keep their prior behavior.
            guard case .localDraft(let otherProviderDraft) = fixture.summary.inputAvailability else {
                Issue.record("Only Claude has the first Ctrl+C exception")
                return
            }
            #expect(release(otherProviderDraft) == .released)
        }
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: prompt))

        if exerciseLaterKeys {
            // A second press can exit the agent. Release cannot reset that history.
            for _ in 0..<2 {
                try pressC(.control)
                guard case .localDraft(let exitDraft) = fixture.summary.inputAvailability else {
                    Issue.record("A possible agent exit must close remote input")
                    return
                }
                #expect(release(exitDraft) == .released)
            }

            // Other modifier combinations remain conservative. Ctrl+C also must
            // not release an existing draft, since a dialog can consume the key.
            for modifiers: NSEvent.ModifierFlags in [[], [.control, .shift], [.control, .option]] {
                try pressC(modifiers)
                guard case .localDraft(let beforeInterrupt) = fixture.summary.inputAvailability else {
                    Issue.record("Expected local input to protect the composer")
                    return
                }
                try pressC(.control)
                guard case .localDraft(let afterInterrupt) = fixture.summary.inputAvailability else {
                    Issue.record("Ctrl+C must not infer that a draft was cleared")
                    return
                }
                #expect(afterInterrupt != beforeInterrupt)
                #expect(release(beforeInterrupt) == .rejected(reason: .draftChanged))
                #expect(release(afterInterrupt) == .released)
            }
        }
        #endif

        let send = RemoteMessageSendRequest(
            conversationID: fixture.conversationID,
            clientRequestID: "after-release",
            expectedInputEpoch: prompt,
            text: "Carry on"
        )
        #expect(fixture.service.performRemoteSend(send, device: device) == .accepted(epoch: prompt))
        #expect(delivered == ["Carry on"])
    }

    @MainActor
    @Test func bootstrappedPromptClosesWhenDesktopStartsWorking() async throws {
        let fixture = try RemoteBootstrapFixture()
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed Codex prompt")
            return
        }

        fixture.sessionRuntimeStore.updateStatus(
            sessionID: fixture.sessionID,
            status: SessionStatus(kind: .working, summary: "Working"),
            at: fixture.confirmedAt.addingTimeInterval(1)
        )
        try await Task.sleep(for: .milliseconds(250))
        #expect(fixture.summary.state == .working)
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .working))

        let result = fixture.service.performRemoteSend(
            RemoteMessageSendRequest(
                conversationID: fixture.conversationID,
                clientRequestID: "status-race",
                expectedInputEpoch: epoch,
                text: "Do not deliver"
            ),
            device: RemoteDeviceRecord(
                name: "Test iPhone",
                scopes: [.read, .send],
                createdAt: fixture.confirmedAt
            )
        )

        #expect(result == .rejected(reason: .surfaceUnavailable))
    }

    @MainActor
    @Test func conversationFilePreviewServesOnlyReferencesTheAgentLinked() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .pi)
        defer { fixture.removeRuntimeFiles() }
        // Outside the session's project root, like a sibling worktree or /tmp.
        let directory = URL(fileURLWithPath: "/tmp/toastty-linked-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let linked = directory.appendingPathComponent("plan.md")
        let unlinked = directory.appendingPathComponent("secret.md")
        try Data("# Linked plan".utf8).write(to: linked)
        try Data("# Secret".utf8).write(to: unlinked)

        #expect(fixture.confirmCurrentLaunchBinding())
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID,
            provider: .pi,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "pi-snapshot-1",
            at: fixture.confirmedAt
        ))
        func ingest(_ payload: ConversationEventPayload, _ fingerprint: String) -> Bool {
            fixture.sessionRuntimeStore.ingestProviderConversationObservation(
                managedSessionID: fixture.sessionID,
                provider: .pi,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: "pi-snapshot-1",
                observation: ProviderTranscriptObservation(
                    timestamp: fixture.confirmedAt.addingTimeInterval(1),
                    fingerprint: fingerprint,
                    payload: .transcript(payload),
                    mayAuthorizeCurrentRuntime: false
                )
            )
        }
        // A link the user typed must not become a grant; only agent output does.
        #expect(ingest(.userMessage(.init(text: "Read [it](\(unlinked.path))")), "managed:pi:user-1"))
        #expect(ingest(
            .assistantMessage(.init(text: "Wrote [the plan](\(linked.path):1).")),
            "managed:pi:assistant-1"
        ))
        _ = fixture.summary

        let previewHandler = try #require(fixture.gatewayHandler.previewHandler)
        func preview(_ reference: String) async throws -> RemotePreviewResponse {
            let response = await previewHandler(.init(
                deviceID: UUID(),
                request: .preview(.init(target: .conversationFile(
                    conversationID: fixture.conversationID, fileReference: reference)))
            ))
            return try JSONDecoder().decode(RemotePreviewResponse.self, from: response.body)
        }

        guard case .document(let document) = try await preview("\(linked.path):1").content else {
            Issue.record("Expected the linked file to preview")
            return
        }
        #expect(document.content == "# Linked plan")
        #expect(document.line == 1)
        // A neighbouring file, even one the user's own message linked, is not granted.
        let refused = try await preview(unlinked.path)
        #expect(refused.content == nil)
        #expect(refused.error != nil)
    }

    @MainActor
    @Test func providerFeedProjectsPiConversationContentWithoutGrantingHistoricalAuthority() throws {
        let fixture = try RemoteBootstrapFixture(agent: .pi)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID,
            provider: .pi,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "pi-snapshot-1",
            at: fixture.confirmedAt
        ))
        #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
            managedSessionID: fixture.sessionID,
            provider: .pi,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "pi-snapshot-1",
            observation: ProviderTranscriptObservation(
                timestamp: fixture.confirmedAt.addingTimeInterval(1),
                fingerprint: "managed:pi:assistant-1",
                payload: .transcript(.assistantMessage(.init(text: "Pi finished the work"))),
                mayAuthorizeCurrentRuntime: false
            )
        ))

        guard case .page(let page) = fixture.service.facadeConversationEvents(
            for: fixture.conversationID,
            after: nil,
            limit: 100
        ) else {
            Issue.record("Expected Pi conversation event page")
            return
        }
        #expect(page.events.contains { event in
            guard case .assistantMessage(let payload) = event.payload else { return false }
            return payload.text == "Pi finished the work"
        })
        guard case .openPrompt = fixture.summary.inputAvailability else {
            Issue.record("Historical feed replay closed the confirmed current prompt")
            return
        }
    }

    @MainActor
    @Test func claudeProviderFeedStabilizationSurvivesLatePassiveObservation() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40)
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID,
            provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "claude-stabilization",
            at: fixture.confirmedAt
        ))
        #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
            managedSessionID: fixture.sessionID,
            provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "claude-stabilization",
            observation: ProviderTranscriptObservation(
                timestamp: fixture.confirmedAt.addingTimeInterval(1),
                fingerprint: "managed:claude:user-1",
                payload: .transcript(.userMessage(.init(text: "Run it")))
            )
        ))
        #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
            managedSessionID: fixture.sessionID,
            provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "claude-stabilization",
            observation: ProviderTranscriptObservation(
                timestamp: fixture.confirmedAt.addingTimeInterval(2),
                fingerprint: "managed:claude:turn-end-1",
                payload: .turnEnded(turnID: "turn-1", reason: .completed)
            )
        ))

        #expect(fixture.summary.state == .awaitingInput)
        #expect(fixture.summary.inputAvailability ==
            .unavailable(reason: .unknownProviderState))

        #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
            managedSessionID: fixture.sessionID,
            provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "claude-stabilization",
            observation: ProviderTranscriptObservation(
                timestamp: fixture.confirmedAt.addingTimeInterval(2.1),
                turnID: "turn-1",
                fingerprint: "managed:claude:assistant-late",
                payload: .transcript(.assistantMessage(.init(text: "Done")))
            )
        ))
        #expect(fixture.summary.inputAvailability ==
            .unavailable(reason: .unknownProviderState))

        await SessionRuntimeStoreTestSupport.waitUntil {
            fixture.summary.inputAvailability.allowsRemoteSend
        }
        #expect(fixture.summary.inputAvailability.allowsRemoteSend)
    }

    /// A transcript replayed from the start reaches phones as one resnapshot
    /// when the replay catches up, not as a page per batch. A phone that opened
    /// the conversation mid-replay overflowed its live buffer and kept a
    /// partial history.
    @MainActor
    @Test(arguments: [false, true])
    func transcriptReplayReachesPhonesAsOneResnapshot(directSession: Bool) async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        if directSession {
            fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
            fixture.service.attachDirectSession(DirectSessionStandIn(
                panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service
            ))
        }
        let recordedAt = Date().addingTimeInterval(-600)
        let conversationID = fixture.conversationID
        func eventCount() -> Int {
            var cursor: ConversationEventCursor?
            var total = 0
            while case .page(let page) = fixture.service.facadeConversationEvents(
                for: conversationID, after: cursor, limit: 200
            ), let last = page.events.last {
                total += page.events.count
                cursor = ConversationEventCursor(projectionRunID: page.projectionRunID,
                    projectionGeneration: page.projectionGeneration, afterSequence: last.sequence)
            }
            return total
        }
        func broadcasts(since start: Int) -> (pages: Int, resnapshots: Int) {
            var pages = 0, resnapshots = 0
            for message in fixture.server.broadcasts.dropFirst(start) {
                switch message {
                case .conversationEvents(let page) where page.conversationID == conversationID: pages += 1
                case .resnapshotRequired(conversationID) : resnapshots += 1
                default: break
                }
            }
            return (pages, resnapshots)
        }

        // A new file at the transcript path makes the tailer replay it from
        // the start, as a relaunch does; 1,000 records span several batches.
        var history = Data()
        for index in 0..<1_000 {
            history.append(try Self.claudeUserLine("Message \(index)", id: "user-\(index)", at: recordedAt))
        }
        let transcriptPath = fixture.resumeRecord.sessionFilePath
        let start = fixture.server.broadcasts.count
        try history.write(to: URL(filePath: transcriptPath + ".new"))
        try FileManager.default.removeItem(atPath: transcriptPath)
        try FileManager.default.moveItem(atPath: transcriptPath + ".new", toPath: transcriptPath)

        // One resnapshot when the file is replaced, one when the replay ends.
        await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 10_000_000_000) {
            broadcasts(since: start).resnapshots >= 2
        }
        // The replaced file starts a fresh generation holding the replay.
        #expect(eventCount() >= 1_000)
        #expect(broadcasts(since: start).pages == 0)
        #expect(broadcasts(since: start).resnapshots == 2)

        // Once caught up, newly read records are broadcast live again.
        // A direct session still only reads historical records from its file.
        let handle = try FileHandle(forWritingTo: URL(filePath: transcriptPath))
        try handle.seekToEnd()
        try handle.write(contentsOf: try Self.claudeUserLine("Appended message", id: "user-live", at: recordedAt))
        try handle.close()
        await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 5_000_000_000) {
            broadcasts(since: start).pages > 0
        }
        #expect(broadcasts(since: start).pages == 1)
    }

    /// Claude compacts an idle session without running a turn, so no Stop
    /// hook follows. Its SessionStart(source: compact) only refreshes the
    /// resume record now; the open prompt must survive it.
    @MainActor
    @Test func claudeIdleCompactionKeepsTheOpenPrompt() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40)
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        let nativeSessionID = fixture.resumeRecord.nativeSessionID
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID,
            provider: .claude,
            nativeSessionID: nativeSessionID,
            snapshotID: "claude:\(nativeSessionID)",
            at: fixture.confirmedAt
        ))
        #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
            managedSessionID: fixture.sessionID,
            provider: .claude,
            nativeSessionID: nativeSessionID,
            snapshotID: "claude:\(nativeSessionID)",
            observation: ProviderTranscriptObservation(
                timestamp: fixture.confirmedAt.addingTimeInterval(1),
                fingerprint: "managed:claude:turn-end-1",
                payload: .turnEnded(turnID: "turn-1", reason: .completed)
            )
        ))
        await SessionRuntimeStoreTestSupport.waitUntil {
            fixture.summary.inputAvailability.allowsRemoteSend
        }
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected an open prompt before compaction")
            return
        }

        // What the compaction's SessionStart hook applies: the same native
        // binding and transcript, captured later.
        var compacted = fixture.resumeRecord
        compacted.capturedAt = fixture.confirmedAt.addingTimeInterval(60)
        #expect(fixture.sessionRuntimeStore.confirmNativeSessionBinding(
            managedSessionID: fixture.sessionID,
            panelID: fixture.panelID,
            record: compacted
        ))
        _ = fixture.publishResumeRecord(capturedAt: compacted.capturedAt)
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.summary.state == .awaitingInput)
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: epoch))
    }


    @MainActor
    @Test func attachmentSendStagesExactBytesDeliversToBoundPanelAndSuppressesReplay() async throws {
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else { Issue.record("Expected prompt"); return }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, submit, panelID, _ in
            #expect(panelID == fixture.panelID)
            #expect(submit)
            delivered.append(text)
            return true
        }
        let attachment = RemoteMessageAttachment(filename: "original.txt", data: Data("uploaded file bytes".utf8))
        let request = RemoteMessageSendRequest(conversationID: fixture.conversationID, clientRequestID: "attachment-delivery",
            expectedInputEpoch: epoch, text: "Read this", attachments: [attachment])
        let http = RemoteGatewayHTTPRequest(method: "POST", path: RemoteAttachmentPolicy.sendPath,
            headers: ["authorization": "Bearer \(try #require(fixture.nativeCredential))", "tailscale-user-login": "owner@example.com"],
            body: try JSONEncoder().encode(request))
        func send() async throws -> RemoteMessageSendResult {
            guard case .deferredAttachments(let deviceID, let body) = fixture.gatewayHandler.handle(http, at: Date()) else {
                throw CocoaError(.coderInvalidValue)
            }
            let response = await fixture.gatewayHandler.resolveAttachments(deviceID: deviceID, body: body)
            return try JSONDecoder().decode(RemoteMessageSendResult.self, from: response.body)
        }
        #expect(try await send() == .accepted(epoch: epoch))
        #expect(delivered.count == 1)
        let directories = try FileManager.default.contentsOfDirectory(at: fixture.attachmentRoot, includingPropertiesForKeys: nil)
        #expect(directories.count == 1)
        let files = try FileManager.default.contentsOfDirectory(at: #require(directories.first), includingPropertiesForKeys: nil)
        let file = try #require(files.first)
        #expect(try Data(contentsOf: file) == attachment.data)
        // Enumeration can resolve /tmp to /private/tmp. Delivery uses the
        // configured runtime spelling, so derive that exact path here.
        let deliveredFile = fixture.attachmentRoot
            .appendingPathComponent(try #require(directories.first).lastPathComponent)
            .appendingPathComponent(file.lastPathComponent)
        #expect(delivered.first == "Read this\n\nRead the following files attached to this message on this Mac:\n`" + deliveredFile.path + "`")
        #expect(try await send() == .duplicate)
        #expect(delivered.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(at: fixture.attachmentRoot, includingPropertiesForKeys: nil).count == 1)

        // Exercise the actual transcript tailer/projection using the exact
        // payload captured at the terminal boundary.
        let observation: [String: Any] = ["timestamp": "2026-08-07T10:00:05.000Z", "type": "event_msg",
            "payload": ["type": "user_message", "message": try #require(delivered.first)]]
        var line = try JSONSerialization.data(withJSONObject: observation)
        line.append(10)
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        try transcript.seekToEnd()
        try transcript.write(contentsOf: line)
        try transcript.close()
        await SessionRuntimeStoreTestSupport.waitUntil {
            guard case .page(let page) = fixture.service.facadeConversationEvents(for: fixture.conversationID, after: nil, limit: 100) else { return false }
            return page.events.contains { event in
                guard case .userMessage(let payload) = event.payload else { return false }
                return payload.clientRequestID == request.clientRequestID && payload.text == request.displayText
            }
        }
        guard case .page(let page) = fixture.service.facadeConversationEvents(for: fixture.conversationID, after: nil, limit: 100) else { Issue.record("Missing projection"); return }
        #expect(page.events.contains { event in
            guard case .userMessage(let payload) = event.payload else { return false }
            return payload.clientRequestID == request.clientRequestID && payload.text == request.displayText
        })
    }

    @MainActor
    @Test func attachmentStagingIsRemovedWhenFinalEpochGateRejects() async throws {
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else { Issue.record("Expected prompt"); return }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var deliveries = 0
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { _, _, _, _ in deliveries += 1; return true }
        let request = RemoteMessageSendRequest(conversationID: fixture.conversationID, clientRequestID: "attachment-stale",
            expectedInputEpoch: epoch.next(), text: "", attachments: [.init(filename: "x.txt", data: Data("private bytes".utf8))])
        let http = RemoteGatewayHTTPRequest(method: "POST", path: RemoteAttachmentPolicy.sendPath,
            headers: ["authorization": "Bearer \(try #require(fixture.nativeCredential))", "tailscale-user-login": "owner@example.com"],
            body: try JSONEncoder().encode(request))
        guard case .deferredAttachments(let deviceID, let body) = fixture.gatewayHandler.handle(http, at: Date()) else { Issue.record("Expected deferred send"); return }
        let response = await fixture.gatewayHandler.resolveAttachments(deviceID: deviceID, body: body)
        #expect(try JSONDecoder().decode(RemoteMessageSendResult.self, from: response.body) == .rejected(reason: .epochMismatch))
        #expect(deliveries == 0)
        #expect(try FileManager.default.contentsOfDirectory(at: fixture.attachmentRoot, includingPropertiesForKeys: nil).isEmpty)
    }

    @Test func attachmentCorrelationRequiresExactDeliveredPromptBeforeProjectingDisplayText() throws {
        let conversationID = RemoteConversationID()
        var request = Self.request(conversationID: conversationID, clientRequestID: "attachment-correlation", text: "Look")
        request.attachments = [.init(filename: "photo.jpg", data: Data([255, 216, 255]))]
        let deliveredText = "Look\nRead files '/private/generated.jpg'"
        var correlator = RemotePendingSendCorrelator()
        correlator.record(request, deliveredText: deliveredText)
        let stamped = correlator.stamp([Self.userObservation(text: deliveredText, fingerprint: "delivered")], for: conversationID)
        let payload = try #require(Self.userPayload(from: stamped[0]))
        #expect(payload.clientRequestID == request.clientRequestID)
        #expect(payload.text == request.displayText)
        correlator.record(request, deliveredText: deliveredText)
        let unmatched = correlator.stamp([Self.userObservation(text: request.displayText, fingerprint: "not-delivered-text")], for: conversationID)
        #expect(Self.userPayload(from: unmatched[0])?.clientRequestID == nil)

        // The text names the files, and the paths that the delivered text
        // lists stay with the message, so a chat can show the files
        // themselves and the Mac can serve their images.
        let stagedPath = "/private/var/remote-access/attachments/A1/9B1E4C2A.jpg"
        let listed = RemoteAttachmentDeliveryText.text("Look", paths: [stagedPath])
        correlator.record(request, deliveredText: listed)
        let withFiles = correlator.stamp([Self.userObservation(text: listed, fingerprint: "listed")], for: conversationID)
        let filesPayload = try #require(Self.userPayload(from: withFiles[0]))
        #expect(filesPayload.text == request.displayText)
        #expect(filesPayload.attachmentPaths == [stagedPath])
        #expect(payload.attachmentPaths == nil, "A delivered text without Toastty's list keeps no paths")
    }

    @MainActor
    @Test func acceptedSendWithoutProviderEchoEmitsUnconfirmedReceipt() async throws {
        let fixture = try RemoteBootstrapFixture(
            sendConfirmationTimeout: .seconds(2)
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in
            .idleAtPrompt
        }
        let panelID = fixture.panelID
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting {
            _, _, deliveredPanelID, _ in deliveredPanelID == panelID
        }

        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID,
            clientRequestID: "missing-provider-echo",
            expectedInputEpoch: epoch,
            text: "Please continue"
        )
        #expect(fixture.service.performRemoteSend(
            request,
            device: RemoteDeviceRecord(
                name: "Test iPhone",
                scopes: [.read, .send],
                createdAt: fixture.confirmedAt
            )
        ).isAccepted)

        await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 3_000_000_000) {
            guard case .page(let page) = fixture.service.facadeConversationEvents(
                for: fixture.conversationID,
                after: nil,
                limit: 100
            ) else {
                return false
            }
            return page.events.contains { event in
                guard case .sendDeliveryUnconfirmed(let payload) = event.payload else {
                    return false
                }
                return payload.clientRequestID == request.clientRequestID
            }
        }
        guard case .page(let page) = fixture.service.facadeConversationEvents(
            for: fixture.conversationID,
            after: nil,
            limit: 100
        ) else {
            Issue.record("Expected conversation event page")
            return
        }
        #expect(page.events.contains { event in
            guard case .sendDeliveryUnconfirmed(let payload) = event.payload else {
                return false
            }
            return payload.clientRequestID == request.clientRequestID
        })

        // The expired request must not consume the next provider echo.
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"task_complete","turn_id":"missing-echo-turn"}"#,
            at: "2026-08-07T10:00:05.000Z"
        ))
        let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let nextEpoch) = reopened.inputAvailability else {
            Issue.record("Expected next prompt after the unconfirmed send")
            return
        }
        let next = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "next-confirmed-send",
            expectedInputEpoch: nextEpoch, text: "A different next message"
        )
        #expect(fixture.service.performRemoteSend(next, device: .init(
            name: "Test iPhone", scopes: [.read, .send], createdAt: fixture.confirmedAt
        )).isAccepted)
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"user_message","message":"A different next message"}"#,
            at: "2026-08-07T10:00:06.000Z"
        ))
        try await Self.waitForReceipt(next.clientRequestID, mode: nil, in: fixture)
    }

    /// Claude Code held a pasted image path in its prompt until the Mac user
    /// pressed Return, 90 s after delivery. The late echo must still confirm
    /// the send for the phone, and that Return must not leave the next prompt
    /// held as a local draft.
    @MainActor
    @Test func claudeEchoAfterTheDeadlineConfirmsTheUnconfirmedSend() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40),
            sendConfirmationTimeout: .milliseconds(300),
            pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        let panelID = fixture.panelID
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting {
            _, _, deliveredPanelID, _ in deliveredPanelID == panelID
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID, provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "claude-late-echo", at: fixture.confirmedAt
        ))
        func observe(_ payload: ProviderObservationPayload, fingerprint: String, offset: TimeInterval) {
            #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
                managedSessionID: fixture.sessionID, provider: .claude,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: "claude-late-echo",
                observation: .init(timestamp: fixture.confirmedAt.addingTimeInterval(offset),
                                   fingerprint: fingerprint, payload: payload)
            ))
        }

        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "held-in-claude-prompt",
            expectedInputEpoch: epoch, text: "Here's another permission case"
        )
        #expect(fixture.service.performRemoteSend(request, device: device).isAccepted)
        await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 3_000_000_000) {
            Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture)
        }
        #expect(Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture))

        fixture.service.noteLocalInput(panelID: fixture.panelID)
        observe(.transcript(.userMessage(.init(text: request.text))), fingerprint: "late-echo", offset: 1)
        try await Self.waitForReceipt(request.clientRequestID, mode: nil, in: fixture, afterUnconfirmedReceipt: true)

        observe(.turnEnded(turnID: "late-turn", reason: .completed), fingerprint: "late-turn-end", offset: 2)
        let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt = reopened.inputAvailability else {
            Issue.record("Expected an open prompt, not \(reopened.inputAvailability)")
            return
        }
    }

    /// A delivered message whose Return the agent did not take starts no
    /// turn, so no turn end opens the prompt again. After the send's deadline
    /// the prompt opens under a new epoch, and the next message can be typed.
    /// The lost message is never typed a second time.
    @MainActor
    @Test(arguments: [AgentKind.claude, .codex])
    func sendThatStartsNoTurnOpensThePromptUnderANewEpoch(_ agent: AgentKind) async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: agent,
            claudePromptStabilizationDelay: .milliseconds(40),
            sendConfirmationTimeout: .milliseconds(300),
            pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })

        let lost = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "lost-send",
            expectedInputEpoch: epoch, text: "First digest"
        )
        #expect(fixture.service.performRemoteSend(lost, device: device) == .accepted(epoch: epoch))
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .working))

        let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let nextEpoch) = reopened.inputAvailability else {
            Issue.record("Expected the prompt to open again, not \(reopened.inputAvailability)")
            return
        }
        #expect(nextEpoch.bindingID == epoch.bindingID)
        #expect(nextEpoch.counter > epoch.counter)
        #expect(Self.hasUnconfirmedReceipt(lost.clientRequestID, in: fixture))

        // A retry of the lost message is not typed, under either epoch.
        var retry = lost
        retry.expectedInputEpoch = nextEpoch
        #expect(fixture.service.performRemoteSend(retry, device: device) == .duplicate)
        #expect(fixture.service.performRemoteSend(lost, device: device) == .duplicate)
        // The consumed epoch cannot send.
        #expect(fixture.service.performRemoteSend(.init(
            conversationID: fixture.conversationID, clientRequestID: "stale-epoch",
            expectedInputEpoch: epoch, text: "Too late"
        ), device: device) == .rejected(reason: .epochMismatch))
        #expect(typed == ["First digest"])

        let next = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "next-send",
            expectedInputEpoch: nextEpoch, text: "Second digest"
        )
        #expect(fixture.service.performRemoteSend(next, device: device) == .accepted(epoch: nextEpoch))
        #expect(typed == ["First digest", "Second digest"])
        // One message for each prompt: the second send consumed it.
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .working))
    }

    /// The agent can take a message after the deadline, when the prompt has
    /// opened again. Its late turn closes that prompt as any turn does, the
    /// message is not typed again, and the next message waits for the turn.
    @MainActor
    @Test func turnThatStartsAfterTheDeadlineClosesTheReopenedPrompt() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40),
            sendConfirmationTimeout: .milliseconds(300),
            pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let observe = Self.claudeFeed(of: fixture, snapshotID: "claude-late-turn")

        let slow = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "slow-send",
            expectedInputEpoch: epoch, text: "Slow digest"
        )
        #expect(fixture.service.performRemoteSend(slow, device: device) == .accepted(epoch: epoch))
        let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let nextEpoch) = reopened.inputAvailability else {
            Issue.record("Expected the prompt to open again, not \(reopened.inputAvailability)")
            return
        }

        // Claude's UserPromptSubmit hook, then the transcript's user record.
        observe(.turnStarted(turnID: "late-turn"), "late-start", 1)
        observe(.transcript(.userMessage(.init(text: slow.text))), "late-echo", 1.1)
        try await Self.waitForReceipt(slow.clientRequestID, mode: nil, in: fixture, afterUnconfirmedReceipt: true)
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .working))
        let next = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "next-send",
            expectedInputEpoch: nextEpoch, text: "Next digest"
        )
        #expect(fixture.service.performRemoteSend(next, device: device) == .rejected(reason: .promptNotOpen))
        #expect(typed == ["Slow digest"])

        observe(.turnEnded(turnID: "late-turn", reason: .completed), "late-end", 2)
        let afterTurn = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let finalEpoch) = afterTurn.inputAvailability else {
            Issue.record("Expected an open prompt after the late turn, not \(afterTurn.inputAvailability)")
            return
        }
        #expect(finalEpoch.counter > nextEpoch.counter)
        var nextAtFinalEpoch = next
        nextAtFinalEpoch.expectedInputEpoch = finalEpoch
        #expect(fixture.service.performRemoteSend(nextAtFinalEpoch, device: device) == .accepted(epoch: finalEpoch))
        #expect(typed == ["Slow digest", "Next digest"])
    }

    /// A person who types at the reopened prompt holds it as a draft, as at
    /// any open prompt: no message is typed into their text. If the agent
    /// then takes the first message late, the rule for every late echo
    /// applies (see `claudeEchoAfterTheDeadlineConfirmsTheUnconfirmedSend`).
    @MainActor
    @Test func macTypingAtTheReopenedPromptHoldsItAsADraft() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40),
            sendConfirmationTimeout: .milliseconds(300),
            pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let observe = Self.claudeFeed(of: fixture, snapshotID: "claude-draft-after-reopen")

        let lost = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "lost-send",
            expectedInputEpoch: epoch, text: "First digest"
        )
        #expect(fixture.service.performRemoteSend(lost, device: device) == .accepted(epoch: epoch))
        let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let nextEpoch) = reopened.inputAvailability else {
            Issue.record("Expected the prompt to open again, not \(reopened.inputAvailability)")
            return
        }

        fixture.service.noteLocalInput(panelID: fixture.panelID)
        guard case .localDraft = fixture.summary.inputAvailability else {
            Issue.record("Expected the Mac draft to hold the prompt, not \(fixture.summary.inputAvailability)")
            return
        }
        #expect(fixture.service.performRemoteSend(.init(
            conversationID: fixture.conversationID, clientRequestID: "next-send",
            expectedInputEpoch: nextEpoch, text: "Second digest"
        ), device: device) == .rejected(reason: .localDraftPresent))
        #expect(typed == ["First digest"])

        observe(.turnStarted(turnID: "late-turn"), "late-start", 1)
        observe(.transcript(.userMessage(.init(text: lost.text))), "late-echo", 1.1)
        try await Self.waitForReceipt(lost.clientRequestID, mode: nil, in: fixture, afterUnconfirmedReceipt: true)
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .working))
        observe(.turnEnded(turnID: "late-turn", reason: .completed), "late-end", 2)
        let afterTurn = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let finalEpoch) = afterTurn.inputAvailability else {
            Issue.record("Expected an open prompt after the late turn, not \(afterTurn.inputAvailability)")
            return
        }
        #expect(finalEpoch.counter > nextEpoch.counter)
        #expect(typed == ["First digest"])
    }

    /// Codex can start the turn of a message after its deadline, and record
    /// the message later still. The late turn closes the reopened prompt, and
    /// the message is typed once.
    @MainActor
    @Test func codexTurnThatStartsAfterTheDeadlineClosesTheReopenedPrompt() async throws {
        let fixture = try RemoteBootstrapFixture(sendConfirmationTimeout: .milliseconds(300), pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let slow = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "slow-codex-send",
            expectedInputEpoch: epoch, text: "Slow digest"
        )
        #expect(fixture.service.performRemoteSend(slow, device: device) == .accepted(epoch: epoch))
        let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let nextEpoch) = reopened.inputAvailability else {
            Issue.record("Expected the prompt to open again, not \(reopened.inputAvailability)")
            return
        }

        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"task_started","turn_id":"late-turn"}"#, at: Self.codexTimestamp(Date())
        ))
        let working = try await Self.waitForSummary(fixture) { $0.inputAvailability == .unavailable(reason: .working) }
        #expect(working.inputAvailability == .unavailable(reason: .working))
        #expect(fixture.service.performRemoteSend(.init(
            conversationID: fixture.conversationID, clientRequestID: "next-send",
            expectedInputEpoch: nextEpoch, text: "Next digest"
        ), device: device) == .rejected(reason: .promptNotOpen))

        // The compaction first, then the turn's message, then its end.
        var lines = Self.codexLine(
            #"{"type":"item_completed","turn_id":"late-turn","item":{"type":"ContextCompaction","id":"compaction-1"}}"#,
            at: Self.codexTimestamp(Date())
        )
        lines.append(Self.codexLine(
            #"{"type":"item_completed","turn_id":"late-turn","item":{"type":"UserMessage","id":"user-1","content":[{"type":"text","text":"Slow digest"}]}}"#,
            at: Self.codexTimestamp(Date())
        ))
        lines.append(Self.codexLine(#"{"type":"task_complete","turn_id":"late-turn"}"#, at: Self.codexTimestamp(Date())))
        try transcript.write(contentsOf: lines)
        let afterTurn = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let finalEpoch) = afterTurn.inputAvailability else {
            Issue.record("Expected an open prompt after the late turn, not \(afterTurn.inputAvailability)")
            return
        }
        #expect(finalEpoch.counter > nextEpoch.counter)
        #expect(typed == ["Slow digest"])
    }

    enum TurnEvidenceBeforeTheDeadline: CaseIterable, Sendable {
        /// The conversation shows the turn start (Claude's UserPromptSubmit hook).
        case conversationTurnStart
        /// Only the session's status reports the turn so far.
        case workingStatus
    }

    /// A send whose turn started keeps the prompt closed when its deadline
    /// passes without the transcript's copy of the message. Only the turn's
    /// end opens the next prompt.
    @MainActor
    @Test(arguments: TurnEvidenceBeforeTheDeadline.allCases)
    func promptStaysClosedAtTheDeadlineWhenATurnStarted(_ evidence: TurnEvidenceBeforeTheDeadline) async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40),
            sendConfirmationTimeout: .milliseconds(300),
            pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { _, _, _, _ in true }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let observe = Self.claudeFeed(of: fixture, snapshotID: "claude-started-turn")
        // A prompt that a finished turn opened, as every prompt after the
        // first one is.
        observe(.transcript(.userMessage(.init(text: "Earlier turn"))), "earlier-user", 1)
        observe(.turnEnded(turnID: "earlier-turn", reason: .completed), "earlier-end", 2)
        let open = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let epoch) = open.inputAvailability else {
            Issue.record("Expected an open prompt, not \(open.inputAvailability)")
            return
        }

        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "started-turn-send",
            expectedInputEpoch: epoch, text: "Digest"
        )
        #expect(fixture.service.performRemoteSend(request, device: device) == .accepted(epoch: epoch))
        switch evidence {
        case .conversationTurnStart:
            observe(.turnStarted(turnID: "turn"), "turn-start", 3)
        case .workingStatus:
            fixture.sessionRuntimeStore.updateStatus(
                sessionID: fixture.sessionID,
                status: SessionStatus(kind: .working, summary: "Working"),
                at: .now
            )
        }
        await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 3_000_000_000) {
            Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture)
        }
        #expect(Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture))
        // The deadline's work ran with the receipt. The prompt did not open.
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.summary.inputAvailability == .unavailable(reason: .working))
    }

    /// Claude Code's StopFailure hook reports a turn that an API error ended:
    /// an error status, then an aborted turn end. The prompt opens again
    /// under a new epoch, and the status keeps the failure.
    @MainActor
    @Test func claudeTurnThatFailsOpensThePromptAndKeepsTheErrorStatus() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40),
            pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let observe = Self.claudeFeed(of: fixture, snapshotID: "claude-failed-turn")

        let first = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "failing-turn-send",
            expectedInputEpoch: epoch, text: "First digest"
        )
        #expect(fixture.service.performRemoteSend(first, device: device) == .accepted(epoch: epoch))
        // UserPromptSubmit: the working status, then the turn start.
        fixture.sessionRuntimeStore.updateStatus(
            sessionID: fixture.sessionID, status: SessionStatus(kind: .working, summary: "Working"), at: .now
        )
        observe(.turnStarted(turnID: nil), "turn-start", 1)
        observe(.transcript(.userMessage(.init(text: first.text))), "user", 1.1)
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch != nil }
        #expect(working.inputAvailability == .unavailable(reason: .working))

        // StopFailure: the error status, then the aborted turn end.
        let failure = SessionStatus(kind: .error, summary: "Error", detail: "API Error: Rate limit reached")
        fixture.sessionRuntimeStore.updateStatus(sessionID: fixture.sessionID, status: failure, at: .now)
        observe(.turnEnded(turnID: nil, reason: .aborted), "turn-failed", 2)

        let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
        guard case .openPrompt(let nextEpoch) = reopened.inputAvailability else {
            Issue.record("Expected the failed turn to open the prompt, not \(reopened.inputAvailability)")
            return
        }
        #expect(nextEpoch.counter > epoch.counter)
        #expect(reopened.state == .awaitingInput)
        // The aborted turn end is not taken for the user's Esc: the session
        // still shows the failure.
        #expect(fixture.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: fixture.sessionID)?.status == failure)

        let next = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "after-failure-send",
            expectedInputEpoch: nextEpoch, text: "Second digest"
        )
        #expect(fixture.service.performRemoteSend(next, device: device) == .accepted(epoch: nextEpoch))
        #expect(typed == ["First digest", "Second digest"])
    }

    /// Feeds observations the way Claude's hooks do: through the session's
    /// provider conversation feed.
    @MainActor
    private static func claudeFeed(
        of fixture: RemoteBootstrapFixture,
        snapshotID: String
    ) -> (ProviderObservationPayload, String, TimeInterval) -> Void {
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID, provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: snapshotID, at: fixture.confirmedAt
        ))
        return { payload, fingerprint, offset in
            #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
                managedSessionID: fixture.sessionID, provider: .claude,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: snapshotID,
                observation: .init(timestamp: fixture.confirmedAt.addingTimeInterval(offset),
                                   fingerprint: fingerprint, payload: payload)
            ))
        }
    }

    /// Claude reads a Steer from its own input queue, possibly long after
    /// the deadline. Its late echo confirms the send but says nothing about
    /// the Mac composer, so a draft typed there stays protected.
    @MainActor
    @Test func lateClaudeSteerEchoKeepsTheMacDraftProtected() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude,
            claudePromptStabilizationDelay: .milliseconds(40),
            steerConfirmationTimeout: .milliseconds(300),
            pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { _, _, _, _ in true }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID, provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "claude-late-steer", at: fixture.confirmedAt
        ))
        func observe(_ payload: ProviderObservationPayload, fingerprint: String, offset: TimeInterval) {
            #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
                managedSessionID: fixture.sessionID, provider: .claude,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: "claude-late-steer",
                observation: .init(timestamp: fixture.confirmedAt.addingTimeInterval(offset),
                                   fingerprint: fingerprint, payload: payload)
            ))
        }
        observe(.transcript(.userMessage(.init(text: "Original task"))), fingerprint: "first-user", offset: 1)
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch != nil }
        let turn = try #require(working.inputControl?.turnEpoch)
        let steer = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "late-steer",
            expectedInputEpoch: turn, text: "Correction", deliveryMode: .steer
        )
        #expect(fixture.service.performRemoteSend(steer, device: device) == .accepted(epoch: turn))
        await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 3_000_000_000) {
            Self.hasUnconfirmedReceipt(steer.clientRequestID, in: fixture)
        }
        #expect(Self.hasUnconfirmedReceipt(steer.clientRequestID, in: fixture))

        fixture.service.noteLocalInput(panelID: fixture.panelID)
        observe(.transcript(.userMessage(.init(text: steer.text))), fingerprint: "late-steer", offset: 2)
        try await Self.waitForReceipt(steer.clientRequestID, mode: .steer, in: fixture, afterUnconfirmedReceipt: true)

        observe(.turnEnded(turnID: "turn-1", reason: .completed), fingerprint: "turn-end", offset: 3)
        let settled = try await Self.waitForSummary(fixture) {
            if case .localDraft = $0.inputAvailability { return true }
            return false
        }
        guard case .localDraft = settled.inputAvailability else {
            Issue.record("Expected the Mac draft to hold the prompt, not \(settled.inputAvailability)")
            return
        }
        #expect(fixture.service.inputAvailability(panelID: fixture.panelID, sessionID: fixture.sessionID) == settled.inputAvailability)
    }

    enum CodexStartedTurnOutcome: CaseIterable, Sendable {
        case recordsMessage
        case endsThenNextTurnRepeatsText
        case neverEnds
        case startedBeforeSend
    }

    /// Codex starts a turn when it accepts input but records the user message
    /// only after pre-turn work such as automatic context compaction, which
    /// can take more than a minute. Real Codex 0.162.1 order: task_started,
    /// ContextCompaction item, UserMessage item, all with the same turn ID.
    @MainActor
    @Test(arguments: CodexStartedTurnOutcome.allCases)
    func codexSendWaitsForATurnThatStartsBeforeRecordingIt(_ outcome: CodexStartedTurnOutcome) async throws {
        let fixture = try RemoteBootstrapFixture(
            sendConfirmationTimeout: .seconds(2),
            codexTurnConfirmationTimeout: outcome == .neverEnds ? .seconds(5) : .seconds(60)
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected confirmed prompt")
            return
        }
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        let panelID = fixture.panelID
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting {
            _, _, deliveredPanelID, _ in deliveredPanelID == panelID
        }
        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "compacting-turn-send",
            expectedInputEpoch: epoch, text: "Ok yeah do that"
        )
        let sentAt = ContinuousClock.now
        #expect(fixture.service.performRemoteSend(request, device: .init(
            name: "Test iPhone", scopes: [.read, .send], createdAt: fixture.confirmedAt
        )).isAccepted)

        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        let startedAt = outcome == .startedBeforeSend ? Date().addingTimeInterval(-60) : Date()
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"task_started","turn_id":"compacting-turn"}"#, at: Self.codexTimestamp(startedAt)
        ))
        await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 1_500_000_000) {
            Self.projectedWorkingStatus(in: fixture)
        }
        guard Self.projectedWorkingStatus(in: fixture) else {
            Issue.record("The turn start was not ingested before the normal deadline")
            return
        }
        try await Task.sleep(until: sentAt.advanced(by: .seconds(3)), clock: .continuous)
        // Past the normal deadline, only a turn that started after the send
        // keeps it pending.
        #expect(Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture) == (outcome == .startedBeforeSend))

        switch outcome {
        case .recordsMessage:
            try transcript.write(contentsOf: Self.codexLine(
                #"{"type":"item_completed","turn_id":"compacting-turn","item":{"type":"ContextCompaction","id":"compaction-1"}}"#,
                at: Self.codexTimestamp(Date())
            ))
            try transcript.write(contentsOf: Self.codexLine(
                #"{"type":"item_completed","turn_id":"compacting-turn","item":{"type":"UserMessage","id":"user-1","content":[{"type":"text","text":"Ok yeah do that"}]}}"#,
                at: Self.codexTimestamp(Date())
            ))
            try await Self.waitForReceipt(request.clientRequestID, mode: nil, in: fixture)
        case .endsThenNextTurnRepeatsText:
            // One write, so the end and the next turn's identical text can
            // arrive in one batch. The end settles the send first, well
            // before the 60-second limit, and the later text cannot claim it.
            let now = Self.codexTimestamp(Date())
            var lines = Self.codexLine(#"{"type":"task_complete","turn_id":"compacting-turn"}"#, at: now)
            lines.append(Self.codexLine(#"{"type":"task_started","turn_id":"next-turn"}"#, at: now))
            lines.append(Self.codexLine(
                #"{"type":"item_completed","turn_id":"next-turn","item":{"type":"UserMessage","id":"user-2","content":[{"type":"text","text":"Ok yeah do that"}]}}"#,
                at: now
            ))
            try transcript.write(contentsOf: lines)
            await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 5_000_000_000) {
                Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture)
            }
            #expect(Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture))
            await SessionRuntimeStoreTestSupport.waitUntil {
                Self.userMessageTexts(in: fixture).contains("Ok yeah do that")
            }
            guard case .page(let page) = fixture.service.facadeConversationEvents(
                for: fixture.conversationID, after: nil, limit: 100
            ) else {
                Issue.record("Expected conversation event page")
                return
            }
            #expect(!page.events.contains { event in
                guard case .userMessage(let payload) = event.payload else { return false }
                return payload.clientRequestID == request.clientRequestID
            })
        case .neverEnds:
            await SessionRuntimeStoreTestSupport.waitUntil(timeoutNanoseconds: 5_000_000_000) {
                Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture)
            }
            #expect(Self.hasUnconfirmedReceipt(request.clientRequestID, in: fixture))
        case .startedBeforeSend:
            break
        }
    }

    private static func codexTimestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    @MainActor
    private static func projectedWorkingStatus(in fixture: RemoteBootstrapFixture) -> Bool {
        guard case .page(let page) = fixture.service.facadeConversationEvents(
            for: fixture.conversationID, after: nil, limit: 100
        ) else { return false }
        return page.events.contains { event in
            guard case .statusChanged(let payload) = event.payload else { return false }
            return payload.state == .working
        }
    }

    @MainActor
    private static func userMessageTexts(in fixture: RemoteBootstrapFixture) -> [String] {
        guard case .page(let page) = fixture.service.facadeConversationEvents(
            for: fixture.conversationID, after: nil, limit: 100
        ) else { return [] }
        return page.events.compactMap { event in
            guard case .userMessage(let payload) = event.payload else { return nil }
            return payload.text
        }
    }

    @MainActor
    private static func hasUnconfirmedReceipt(_ clientRequestID: String, in fixture: RemoteBootstrapFixture) -> Bool {
        guard case .page(let page) = fixture.service.facadeConversationEvents(
            for: fixture.conversationID, after: nil, limit: 100
        ) else { return false }
        return page.events.contains { event in
            guard case .sendDeliveryUnconfirmed(let payload) = event.payload else { return false }
            return payload.clientRequestID == clientRequestID
        }
    }

    @MainActor
    @Test func activationMintsIdentityBeforeListeningAndDisableRemovesLiveTracking() throws {
        let store = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let selection = try #require(store.state.selectedWorkspaceSelection())
        let panelID = try #require(selection.workspace.focusedPanelID)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.startSession(
            sessionID: "remote-lifecycle-session",
            agent: .codex,
            panelID: panelID,
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: Date(timeIntervalSince1970: 1_786_000_000)
        )
        let terminalRuntimeRegistry = TerminalRuntimeRegistry()
        let server = RemoteAccessGatewayServerSpy()
        let runtimeHome = "/tmp/toastty-remote-access-lifecycle-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: runtimeHome) }
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: "/tmp/toastty-remote-access-test-home",
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome]
        )
        let service = RemoteAccessService(
            store: store,
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            sessionRuntimeStore: sessionRuntimeStore,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            runtimePaths: runtimePaths,
            port: 42_999,
            initiallyEnabled: false,
            gatewayServerFactory: { _ in server }
        )

        #expect(service.activationState == .off)
        #expect(terminalRuntimeRegistry.localInputObserver == nil)
        #expect(Self.remoteConversationID(panelID: panelID, in: store) == nil)
        #expect(server.startCallCount == 0)

        service.setEnabled(true, persist: false)

        let conversationID = try #require(Self.remoteConversationID(panelID: panelID, in: store))
        #expect(service.activationState == .starting)
        #expect(service.isEnabled)
        #expect(service.isReady == false)
        #expect(service.listeningPort == nil)
        #expect(terminalRuntimeRegistry.localInputObserver != nil)
        #expect(server.startedPorts == [42_999])
        service.issuePairingCode()
        #expect(service.currentPairingCode == nil)
        #expect(service.facadeConversationEvents(
            for: conversationID,
            after: nil,
            limit: 10
        ) != .conversationNotFound)

        server.reportReady(port: 42_999)

        #expect(service.activationState == .ready(port: 42_999))
        #expect(service.isReady)
        #expect(service.listeningPort == 42_999)

        server.reportWebSocketCounts(total: 2, native: 1)
        #expect(service.connectedClientCount == 2)
        #expect(service.connectedNativeClientCount == 1)

        service.setEnabled(false, persist: false)

        #expect(service.activationState == .off)
        #expect(service.isEnabled == false)
        #expect(service.connectedClientCount == 0)
        #expect(service.connectedNativeClientCount == 0)
        #expect(terminalRuntimeRegistry.localInputObserver == nil)
        #expect(server.stopCallCount == 1)
        #expect(Self.remoteConversationID(panelID: panelID, in: store) == conversationID)
        #expect(service.facadeConversationEvents(
            for: conversationID,
            after: nil,
            limit: 10
        ) == .conversationNotFound)

        // A delayed callback from a cancelled listener cannot reopen access.
        server.reportReady(port: 42_999)
        #expect(service.activationState == .off)
        #expect(server.stopCallCount == 2)

        server.reportFailure()
        #expect(service.activationState == .off)
        #expect(server.stopCallCount == 2)
    }

    @MainActor
    @Test func listenerFailureReturnsToNonPairableStateAndRemovesObservers() throws {
        let store = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        let terminalRuntimeRegistry = TerminalRuntimeRegistry()
        let server = RemoteAccessGatewayServerSpy()
        let runtimeHome = "/tmp/toastty-remote-access-failure-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: runtimeHome) }
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: "/tmp/toastty-remote-access-test-home",
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome]
        )
        let service = RemoteAccessService(
            store: store,
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            sessionRuntimeStore: sessionRuntimeStore,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            runtimePaths: runtimePaths,
            port: 42_998,
            initiallyEnabled: false,
            gatewayServerFactory: { _ in server }
        )

        service.setEnabled(true, persist: false)
        #expect(service.activationState == .starting)
        #expect(terminalRuntimeRegistry.localInputObserver != nil)

        server.reportFailure()

        #expect(service.isEnabled == false)
        #expect(service.isReady == false)
        #expect(service.startupError != nil)
        #expect(terminalRuntimeRegistry.localInputObserver == nil)
        #expect(server.stopCallCount == 1)

        service.setEnabled(true, persist: false)
        #expect(service.activationState == .starting)
        #expect(terminalRuntimeRegistry.localInputObserver != nil)
        #expect(server.startCallCount == 2)

        server.reportReady(port: 42_998)
        #expect(service.activationState == .ready(port: 42_998))

        server.reportFailure()
        #expect(service.isEnabled == false)
        #expect(service.isReady == false)
        #expect(service.startupError != nil)
        #expect(terminalRuntimeRegistry.localInputObserver == nil)
        #expect(server.stopCallCount == 2)
    }

    @MainActor
    private static func remoteConversationID(panelID: UUID, in store: AppStore) -> RemoteConversationID? {
        for workspace in store.state.workspacesByID.values {
            guard case .terminal(let terminalState) = workspace.panels[panelID] else { continue }
            return terminalState.remoteConversationID
        }
        return nil
    }

    private static func request(
        conversationID: RemoteConversationID,
        clientRequestID: String,
        text: String
    ) -> RemoteMessageSendRequest {
        RemoteMessageSendRequest(
            conversationID: conversationID,
            clientRequestID: clientRequestID,
            expectedInputEpoch: RemoteInputEpoch(bindingID: UUID(), counter: 1),
            text: text
        )
    }

    private static func userObservation(
        text: String,
        fingerprint: String
    ) -> ProviderTranscriptObservation {
        ProviderTranscriptObservation(
            timestamp: Date(timeIntervalSince1970: 1_786_000_000),
            fingerprint: fingerprint,
            payload: .transcript(.userMessage(ConversationUserMessagePayload(
                text: text,
                origin: .unknown
            )))
        )
    }

    private static func userPayload(
        from observation: ProviderTranscriptObservation
    ) -> ConversationUserMessagePayload? {
        guard case .transcript(.userMessage(let payload)) = observation.payload else {
            return nil
        }
        return payload
    }
}

@MainActor
private final class RemoteBootstrapFixture {
    let store: AppStore
    let sessionRuntimeStore: SessionRuntimeStore
    let terminalRuntimeRegistry: TerminalRuntimeRegistry
    let server: RemoteAccessGatewayServerSpy
    let gatewayHandler: RemoteGatewayRequestHandler
    let service: RemoteAccessService
    let panelID: UUID
    let sessionID: String
    let conversationID: RemoteConversationID
    let resumeRecord: ManagedAgentResumeRecord
    let confirmedAt: Date
    let runtimeHome: String
    let nativeCredential: String?
    let attachmentRoot: URL

    init(
        agent: AgentKind = .codex,
        statusKind: SessionStatusKind = .idle,
        codexStatusTrackingSource: CodexStatusTrackingSource? = nil,
        claudePromptStabilizationDelay: Duration = .milliseconds(500),
        sendConfirmationTimeout: Duration = .seconds(10),
        steerConfirmationTimeout: Duration = .seconds(180),
        codexTurnConfirmationTimeout: Duration = .seconds(300),
        localDraftEpochBroadcastInterval: Duration = .milliseconds(500),
        pairNativeDevice: Bool = false,
        pushConfiguration: RemotePushConfiguration? = nil,
        pushRelay: any RemotePushRelaying = RemotePushRelayClient(),
        pushMacPresence: @escaping @MainActor () -> RemotePushMacPresence = { .init(screenIsLocked: false, idleSeconds: 120) },
        pendingPushCleanupCount: Int = 0,
        closesSessions: Bool = false
    ) throws {
        store = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let selection = try #require(store.state.selectedWorkspaceSelection())
        panelID = try #require(selection.workspace.focusedPanelID)
        sessionID = "remote-bootstrap-\(UUID().uuidString)"
        confirmedAt = Date(timeIntervalSince1970: 1_786_000_000)
        runtimeHome = "/tmp/toastty-remote-bootstrap-\(UUID().uuidString)"
        let transcriptURL = URL(filePath: runtimeHome + "-transcript.jsonl")
        try Data().write(to: transcriptURL)
        resumeRecord = ManagedAgentResumeRecord(
            agent: agent,
            nativeSessionID: "native-\(UUID().uuidString)",
            sessionFilePath: transcriptURL.path,
            cwd: "/repo",
            capturedAt: confirmedAt
        )

        sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.startSession(
            sessionID: sessionID,
            agent: agent,
            panelID: panelID,
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            usesSessionStatusNotifications: codexStatusTrackingSource != nil,
            codexStatusTrackingSource: codexStatusTrackingSource ?? .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: confirmedAt
        )
        sessionRuntimeStore.updateStatus(
            sessionID: sessionID,
            status: SessionStatus(kind: statusKind, summary: String(describing: statusKind)),
            at: confirmedAt
        )
        terminalRuntimeRegistry = TerminalRuntimeRegistry()
        let gatewayServer = RemoteAccessGatewayServerSpy()
        server = gatewayServer
        var capturedHandler: RemoteGatewayRequestHandler?
        let runtimePaths = ToasttyRuntimePaths.resolve(
            homeDirectoryPath: "/tmp/toastty-remote-access-test-home",
            environment: [ToasttyRuntimePaths.environmentKey: runtimeHome]
        )
        attachmentRoot = runtimePaths.remoteAccessDirectoryURL.appendingPathComponent("attachments")
        if pairNativeDevice {
            let devices = RemoteDeviceStore(fileURL: runtimePaths.remoteAccessDevicesFileURL)
            let now = Date()
            let offer = try devices.issueNativePairingOffer(gatewayURL: URL(string: "https://test.tailnet.ts.net")!, at: now)
            guard case .paired(let device, let token) = try devices.redeemNativePairingOffer(using: .qr(offerID: offer.id, secret: offer.qrPayload.secret), deviceName: "Test phone", tailscaleLogin: "owner@example.com", at: now) else { throw CocoaError(.coderInvalidValue) }
            nativeCredential = token
            if pendingPushCleanupCount > 0 {
                let configuration = try #require(pushConfiguration)
                for _ in 0..<pendingPushCleanupCount {
                    try devices.setPushRegistration(.init(registrationID: UUID(), sendToken: String(repeating: "A", count: 43), relayID: configuration.relayID), forDevice: device.id, configuration: configuration)
                    try devices.setPushRegistration(nil, forDevice: device.id, configuration: configuration)
                }
            }
        } else { nativeCredential = nil }
        let sessionCloseController = closesSessions ? SessionCloseController(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            focusedPanelCommandController: FocusedPanelCommandController(
                store: store,
                runtimeRegistry: terminalRuntimeRegistry,
                slotFocusRestoreCoordinator: SlotFocusRestoreCoordinator(),
                shouldConfirmClose: false
            ),
            terminalCloseAssessment: { _ in TerminalCloseConfirmationAssessment(requiresConfirmation: true) },
            localDocumentCloseConfirmationState: { _ in nil },
            shouldBypassConfirmation: false
        ) : nil
        service = RemoteAccessService(
            store: store,
            annotationStyleStore: AnnotationStyleStore(runtimePaths: runtimePaths),
            sessionRuntimeStore: sessionRuntimeStore,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            runtimePaths: runtimePaths,
            sessionCloseController: sessionCloseController,
            port: 42_997,
            initiallyEnabled: false,
            claudePromptStabilizationDelay: claudePromptStabilizationDelay,
            sendConfirmationTimeout: sendConfirmationTimeout,
            steerConfirmationTimeout: steerConfirmationTimeout,
            codexTurnConfirmationTimeout: codexTurnConfirmationTimeout,
            localDraftEpochBroadcastInterval: localDraftEpochBroadcastInterval,
            pushConfiguration: pushConfiguration,
            pushRelay: pushRelay,
            pushMacPresence: pushMacPresence,
            gatewayServerFactory: { handler in
                capturedHandler = handler
                return gatewayServer
            }
        )
        gatewayHandler = try #require(capturedHandler)
        service.setEnabled(true, persist: false)
        server.reportReady(port: 42_997)
        conversationID = try #require(Self.remoteConversationID(panelID: panelID, in: store))
        guard publishResumeRecord(
            capturedAt: confirmedAt.addingTimeInterval(-60)
        ) else {
            throw RemoteBootstrapFixtureError.couldNotPublishResumeRecord
        }
    }

    var summary: RemoteConversationSummary {
        service.facadeSessionList(at: confirmedAt).conversations.first {
            $0.conversationID == conversationID
        }!
    }

    func setPushRegistration(_ registration: RemoteGatewayPushRegistration?) throws {
        let request = RemoteGatewayHTTPRequest(method: "POST", path: RemotePushPolicy.registrationPath,
            headers: ["authorization": "Bearer \(try #require(nativeCredential))", "tailscale-user-login": "owner@example.com"],
            body: try JSONEncoder().encode(RemoteGatewayPushRegistrationRequest(registration: registration)))
        guard case .respond(let response) = gatewayHandler.handle(request, at: .now), response.status == 200 else { throw CocoaError(.coderInvalidValue) }
    }

    func pushConfigurationResponse() throws -> RemoteGatewayPushConfigurationResponse {
        let request = RemoteGatewayHTTPRequest(method: "GET", path: RemotePushPolicy.configurationPath,
            headers: ["authorization": "Bearer \(try #require(nativeCredential))", "tailscale-user-login": "owner@example.com"], body: Data())
        guard case .respond(let response) = gatewayHandler.handle(request, at: .now) else { throw CocoaError(.coderInvalidValue) }
        return try JSONDecoder().decode(RemoteGatewayPushConfigurationResponse.self, from: response.body)
    }

    func pairAnotherPushDevice(configuration: RemotePushConfiguration) throws -> UUID {
        service.tailnetOrigin = "https://test.tailnet.ts.net"
        service.issueNativePairingOffer()
        let offer = try #require(service.currentNativePairingOffer)
        let exchange = RemoteGatewayNativePairingExchangeRequest(deviceName: "Second phone", offerID: offer.id, secret: offer.qrPayload.secret)
        let headers = ["tailscale-user-login": "second@example.com"]
        guard case .respond(let paired) = gatewayHandler.handle(.init(method: "POST", path: "/v1/native-pairing/exchange", headers: headers,
            body: try JSONEncoder().encode(exchange)), at: .now), paired.status == 200 else { throw CocoaError(.coderInvalidValue) }
        let native = try ConversationEventCoding.makeDecoder().decode(RemoteGatewayNativePairingExchangeResponse.self, from: paired.body)
        let registration = RemoteGatewayPushRegistration(registrationID: UUID(), sendToken: String(repeating: "A", count: 43), relayID: configuration.relayID)
        guard case .respond(let saved) = gatewayHandler.handle(.init(method: "POST", path: RemotePushPolicy.registrationPath,
            headers: ["authorization": "Bearer \(native.credential)", "tailscale-user-login": "second@example.com"],
            body: try JSONEncoder().encode(RemoteGatewayPushRegistrationRequest(registration: registration))), at: .now), saved.status == 200 else { throw CocoaError(.coderInvalidValue) }
        return registration.registrationID
    }

    func confirmCurrentLaunchBinding() -> Bool {
        let confirmed = sessionRuntimeStore.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: resumeRecord
        )
        let published = publishResumeRecord()
        return confirmed && published
    }

    var currentResumeRecord: ManagedAgentResumeRecord? {
        for workspace in store.state.workspacesByID.values {
            guard case .terminal(let terminalState) = workspace.panels[panelID] else { continue }
            return terminalState.resumeRecord
        }
        return nil
    }

    func publishResumeRecord(capturedAt: Date? = nil) -> Bool {
        var record = resumeRecord
        if let capturedAt {
            record.capturedAt = capturedAt
        }
        return store.send(.updateTerminalPanelResumeRecord(
            panelID: panelID,
            resumeRecord: record
        ))
    }

    func removeRuntimeFiles() {
        service.setEnabled(false, persist: false)
        try? FileManager.default.removeItem(atPath: runtimeHome)
        try? FileManager.default.removeItem(atPath: resumeRecord.sessionFilePath)
    }

    private static func remoteConversationID(
        panelID: UUID,
        in store: AppStore
    ) -> RemoteConversationID? {
        for workspace in store.state.workspacesByID.values {
            guard case .terminal(let terminalState) = workspace.panels[panelID] else { continue }
            return terminalState.remoteConversationID
        }
        return nil
    }
}

private enum RemoteBootstrapFixtureError: Error {
    case couldNotPublishResumeRecord
}

/// The done-mark request as the v0.9.2 Mac decodes it.
private struct ReleasedWorkspaceDoneRequest: Decodable {
    var protocolVersion: String
    var workspaceID: UUID
    var done: Bool
}

/// The done-mark response as the v0.9.2 iPhone app decodes it: a result
/// outside these cases fails the decode, and the app reports a failed
/// connection.
private struct ReleasedWorkspaceDoneResponse: Decodable {
    enum Result: String, Decodable {
        case updated, unchanged
        case notSubspace = "not_subspace"
        case workInProgress = "work_in_progress"
        case workspaceNotFound = "workspace_not_found"
    }

    var protocolVersion: String
    var result: Result
}

extension RemoteAccessServiceSafetyTests {
    @MainActor
    @Test func localClaudeQuestionUsesTheLiveSubscriptionWithRemoteAccessOff() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .working)
        defer { fixture.removeRuntimeFiles(); fixture.sessionRuntimeStore.reset() }
        let subscription = fixture.service.subscribeToConversation(inPanel: fixture.panelID)
        defer { subscription.cancel() }
        fixture.service.setEnabled(false, persist: false)
        #expect(fixture.confirmCurrentLaunchBinding())

        let questions = [RemoteInteractionQuestion(id: "q0", header: "Color", question: "Choose a color",
            options: [.init(id: "blue", label: "Blue"), .init(id: "green", label: "Green")])]
        let responseID = UUID().uuidString
        let now = Date()
        func hook(_ phase: ClaudeQuestionHookRequest.Phase, _ event: ClaudeQuestionHookEvent.EventName) -> ClaudeQuestionHookRequest {
            .init(phase: phase, sessionID: fixture.sessionID, panelID: fixture.panelID,
                  event: .init(eventName: event, nativeSessionID: fixture.resumeRecord.nativeSessionID,
                               promptID: "prompt", transcriptPath: fixture.resumeRecord.sessionFilePath,
                               providerCallID: phase == .observe ? "color-call" : nil, questions: questions),
                  responseID: phase == .begin ? responseID : nil)
        }
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(hook(.observe, .preToolUse), at: now).status == .observed)
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(hook(.begin, .permissionRequest), at: now).status == .pending)
        let snapshot = try #require(subscription.snapshot(at: now))
        let interaction = try #require(snapshot.pendingInteractions.first)
        let request = RemoteQuestionAnswerRequest(
            conversationID: snapshot.summary.conversationID, interactionID: interaction.id,
            responseID: responseID, expectedInputEpoch: interaction.inputEpoch,
            clientRequestID: "mac", answers: [.init(questionID: "q0", text: "Purple")]
        )

        var wrongConversation = request
        wrongConversation.conversationID = RemoteConversationID()
        #expect(subscription.answerQuestion(wrongConversation) == .rejected(reason: .notBound))
        var stale = request
        stale.expectedInputEpoch = .init(bindingID: UUID(), counter: 1)
        #expect(subscription.answerQuestion(stale) == .rejected(reason: .epochMismatch))
        fixture.service.setSessionWriteEnabled(false, for: snapshot.summary.conversationID)
        #expect(fixture.service.isEnabled == false)
        #expect(subscription.answerQuestion(request) == .submitted)
        #expect(subscription.answerQuestion(request) == .duplicate)
        var differentAnswer = request
        differentAnswer.answers = [.init(questionID: "q0", selectedOptionIDs: ["blue"])]
        #expect(subscription.answerQuestion(differentAnswer) == .rejected(reason: .alreadySubmitted))
        let poll = ClaudeQuestionHookRequest(phase: .poll, sessionID: fixture.sessionID,
                                             panelID: fixture.panelID, responseID: responseID)
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(poll, at: now).answers == request.answers)
        subscription.cancel()
        #expect(subscription.answerQuestion(request) == .rejected(reason: .notBound))
    }

    @MainActor
    @Test func cursorHookHistoryAndRemoteSendWorkWithoutAResumeRecord() throws {
        let fixture = try Self.cursorFixtureWithoutResumeRecord()
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.currentResumeRecord == nil)
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, submit, panelID, _ in
            #expect(panelID == fixture.panelID)
            #expect(submit)
            delivered.append(text)
            return true
        }
        let device = RemoteDeviceRecord(name: "Phone", scopes: [.read, .send], createdAt: fixture.confirmedAt)
        #expect(fixture.observeCursorHook("sessionStart"))
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
        let binding = try #require(fixture.sessionRuntimeStore.nativeSessionBindingConfirmation(for: fixture.sessionID))
        #expect(binding.nativeSessionID == "cursor-root")
        #expect(binding.sessionFilePath.isEmpty)
        #expect(fixture.service.performRemoteSend(
            .init(conversationID: fixture.conversationID, clientRequestID: "cursor-startup-send",
                  expectedInputEpoch: .init(bindingID: UUID(), counter: 1), text: "Do not deliver"),
            device: device
        ) == .rejected(reason: .promptNotOpen))
        #expect(delivered.isEmpty)

        let firstPrompt = "  Explain the change\nwith examples. "
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", generationID: "generation-1", text: firstPrompt))
        #expect(fixture.observeCursorHook("afterAgentResponse", generationID: "generation-1", text: "The change is complete."))
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
        #expect(fixture.observeCursorHook("stop", generationID: "generation-1"))
        let events = try Self.cursorEvents(in: fixture)
        #expect(events.contains {
            guard case .userMessage(let message) = $0.payload else { return false }
            return message.text == firstPrompt && $0.provider == .cursor && $0.turnID == "generation-1"
        })
        #expect(events.contains {
            guard case .assistantMessage(let message) = $0.payload else { return false }
            return message.text == "The change is complete." && $0.provider == .cursor
        })
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected a matching Cursor stop to open the root prompt")
            return
        }

        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "cursor-send",
            expectedInputEpoch: epoch, text: "  Continue\nwith the next change. "
        )
        #expect(fixture.service.performRemoteSend(request, device: device) == .accepted(epoch: epoch))
        #expect(fixture.service.performRemoteSend(request, device: device) == .duplicate)
        #expect(delivered == [request.text])
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", generationID: "generation-2", text: request.text))
        let confirmedEvents = try Self.cursorEvents(in: fixture)
        #expect(confirmedEvents.contains {
            guard case .userMessage(let message) = $0.payload else { return false }
            return message.text == request.text && message.clientRequestID == request.clientRequestID
        })
        #expect(fixture.currentResumeRecord == nil)
    }

    @MainActor
    @Test func cursorNestedStaleAndDuplicateCompletionCannotChangeRemoteAuthority() throws {
        let fixture = try Self.cursorFixtureWithoutResumeRecord()
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.observeCursorHook("sessionStart"))
        #expect(fixture.observeCursorHook("sessionStart", conversationID: "nested-root") == false)
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", generationID: "generation-1", text: "First turn"))
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", generationID: "generation-2", text: "Current turn"))
        #expect(fixture.observeCursorHook("stop", generationID: "generation-1") == false)
        #expect(fixture.observeCursorHook("afterAgentResponse", conversationID: "nested-root", generationID: "generation-2", text: "Wrong answer") == false)
        #expect(fixture.observeCursorHook("stop", conversationID: "nested-root", generationID: "generation-2") == false)
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
        #expect(fixture.observeCursorHook("afterAgentResponse", generationID: "generation-2", text: "Current answer"))
        #expect(fixture.observeCursorHook("stop", generationID: "generation-2"))
        let availability = fixture.summary.inputAvailability
        #expect(availability.allowsRemoteSend)
        let events = try Self.cursorEvents(in: fixture)
        #expect(fixture.observeCursorHook("stop", generationID: "generation-2") == false)
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", generationID: "generation-1", text: "Stale prompt") == false)
        #expect(fixture.summary.inputAvailability == availability)
        #expect(try Self.cursorEvents(in: fixture) == events)
    }

    @MainActor
    @Test func cursorDelayedResponsePreservesLocalDraftAndCannotReopenRemoteSend() throws {
        let fixture = try Self.cursorFixtureWithoutResumeRecord()
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.observeCursorHook("sessionStart"))
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", generationID: "generation-1", text: "First turn"))
        #expect(fixture.observeCursorHook("stop", generationID: "generation-1"))
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected completed Cursor root prompt")
            return
        }
        fixture.service.noteLocalInput(panelID: fixture.panelID)
        let draftAvailability = fixture.summary.inputAvailability
        #expect(draftAvailability.allowsRemoteSend == false)
        #expect(fixture.observeCursorHook("afterAgentResponse", generationID: "generation-1", text: "Delayed answer"))
        #expect(fixture.summary.inputAvailability == draftAvailability)
        #expect(try Self.cursorEvents(in: fixture).contains {
            guard case .assistantMessage(let message) = $0.payload else { return false }
            return message.text == "Delayed answer"
        })

        var deliveries = 0
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { _, _, _, _ in
            deliveries += 1
            return true
        }
        let result = fixture.service.performRemoteSend(
            .init(conversationID: fixture.conversationID, clientRequestID: "cursor-local-draft",
                  expectedInputEpoch: epoch, text: "Do not deliver"),
            device: .init(name: "Phone", scopes: [.read, .send], createdAt: fixture.confirmedAt)
        )
        #expect(result == .rejected(reason: .localDraftPresent))
        #expect(deliveries == 0)
    }

    @MainActor
    @Test func cursorSessionEndClosesRemotePromptAndNewRootStartsFreshHistory() throws {
        let fixture = try Self.cursorFixtureWithoutResumeRecord()
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.observeCursorHook("sessionStart"))
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", generationID: "generation-1", text: "Old prompt"))
        #expect(fixture.observeCursorHook("afterAgentResponse", generationID: "generation-1", text: "Old answer"))
        #expect(fixture.observeCursorHook("stop", generationID: "generation-1"))
        #expect(fixture.summary.inputAvailability.allowsRemoteSend)
        let oldGeneration = fixture.summary.projectionGeneration

        #expect(fixture.observeCursorHook("sessionEnd"))
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
        #expect(fixture.sessionRuntimeStore.nativeSessionBindingConfirmation(for: fixture.sessionID) == nil)
        #expect(fixture.observeCursorHook("afterAgentResponse", generationID: "generation-1", text: "Ended response") == false)
        #expect(fixture.observeCursorHook("stop", generationID: "generation-1") == false)

        #expect(fixture.observeCursorHook("sessionStart", conversationID: "cursor-new-root"))
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
        #expect(fixture.observeCursorHook("beforeSubmitPrompt", conversationID: "cursor-new-root", generationID: "generation-new", text: "New prompt"))
        #expect(fixture.observeCursorHook("afterAgentResponse", conversationID: "cursor-new-root", generationID: "generation-new", text: "New answer"))
        #expect(fixture.observeCursorHook("stop", conversationID: "cursor-new-root", generationID: "generation-new"))
        #expect(fixture.summary.inputAvailability.allowsRemoteSend)
        #expect(fixture.summary.projectionGeneration != oldGeneration)
        let events = try Self.cursorEvents(in: fixture)
        let text = events.compactMap { event -> String? in
            switch event.payload {
            case .userMessage(let message): return message.text
            case .assistantMessage(let message): return message.text
            default: return nil
            }
        }
        #expect(text == ["New prompt", "New answer"])
        #expect(fixture.currentResumeRecord == nil)
    }

    @MainActor
    private static func cursorFixtureWithoutResumeRecord() throws -> RemoteBootstrapFixture {
        let fixture = try RemoteBootstrapFixture(agent: .cursor)
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))
        try FileManager.default.removeItem(atPath: fixture.resumeRecord.sessionFilePath)
        #expect(fixture.currentResumeRecord == nil)
        return fixture
    }

    @MainActor
    private static func cursorEvents(in fixture: RemoteBootstrapFixture) throws -> [ConversationEvent] {
        guard case .page(let page) = fixture.service.facadeConversationEvents(
            for: fixture.conversationID, after: nil, limit: 100
        ) else {
            Issue.record("Expected Cursor remote API history")
            return []
        }
        return page.events
    }
}

@MainActor
private extension RemoteBootstrapFixture {
    func observeCursorHook(
        _ name: String,
        conversationID: String = "cursor-root",
        generationID: String? = nil,
        text: String? = nil
    ) -> Bool {
        let status: SessionStatus?
        switch name {
        case "sessionStart": status = .init(kind: .idle, summary: "Waiting")
        case "beforeSubmitPrompt": status = .init(kind: .working, summary: "Working")
        case "stop": status = .init(kind: .ready, summary: "Ready")
        default: status = nil
        }
        return sessionRuntimeStore.handleCursorHookEvent(
            sessionID: sessionID,
            event: .init(hookEventName: name, conversationID: conversationID,
                         generationID: generationID, status: status, text: text),
            at: confirmedAt.addingTimeInterval(1)
        )
    }
}

@MainActor
private final class RemotePushRelaySpy: RemotePushRelaying {
    var notifications: [RemotePushSessionNotification] = []
    var registrations: [RemoteDevicePushRegistration] = []
    var revoked: [RemoteDevicePushRegistration] = []
    var sendOutcome: RemotePushSendOutcome = .accepted
    var revokeSucceeds = false
    var holdSend = false
    var heldRegistrationID: UUID?
    var sendContinuation: CheckedContinuation<RemotePushSendOutcome, Never>?
    var holdRevoke = false
    var revokeContinuation: CheckedContinuation<Bool, Never>?

    func send(_ notification: RemotePushSessionNotification, to registration: RemoteDevicePushRegistration) async -> RemotePushSendOutcome {
        notifications.append(notification)
        registrations.append(registration)
        if holdSend && (heldRegistrationID == nil || heldRegistrationID == registration.registrationID) {
            return await withCheckedContinuation { sendContinuation = $0 }
        }
        return sendOutcome
    }

    func send(_ notification: RemotePushTaskNotification, to registration: RemoteDevicePushRegistration) async -> RemotePushSendOutcome {
        registrations.append(registration)
        return sendOutcome
    }

    func revoke(_ registration: RemoteDevicePushRegistration) async -> Bool {
        revoked.append(registration)
        if holdRevoke { return await withCheckedContinuation { revokeContinuation = $0 } }
        return revokeSucceeds
    }
}

@MainActor
private final class RemoteAccessGatewayServerSpy: RemoteAccessGatewayServing {
    var onWebSocketCountsChanged: ((RemoteAccessWebSocketCounts) -> Void)?
    var onDeviceRevoked: ((UUID) -> Void)?
    var onListenerReady: ((UInt16) -> Void)?
    var onListenerFailed: ((RemoteAccessListenerFailure) -> Void)?
    var readyPortOnStart: UInt16?
    var startError: NWError?

    private(set) var startedPorts: [UInt16] = []
    private(set) var stopCallCount = 0
    private(set) var broadcasts: [RemoteGatewayStreamMessage] = []

    var sessionListSnapshots: [RemoteSessionListSnapshot] {
        broadcasts.compactMap { message in
            guard case .sessionList(let snapshot) = message else { return nil }
            return snapshot
        }
    }

    var startCallCount: Int {
        startedPorts.count
    }

    func start(port: UInt16) throws {
        startedPorts.append(port)
        if let startError { throw startError }
        if let readyPortOnStart { reportReady(port: readyPortOnStart) }
    }

    func stop() {
        stopCallCount += 1
    }

    func disconnectWebSockets(for _: UUID) {}
    func disconnectAllWebSockets() {}
    func broadcast(_ message: RemoteGatewayStreamMessage) {
        broadcasts.append(message)
    }

    /// As the real server: live text goes to native clients only, in the
    /// order of the other frames.
    var nativeClientCount = 0

    func broadcastLiveText(_ liveText: RemoteConversationLiveText) -> Int {
        guard nativeClientCount > 0 else { return 0 }
        broadcasts.append(.conversationLiveText(liveText))
        return liveText.text?.text.utf8.count ?? 1
    }

    var liveTexts: [RemoteConversationLiveText] {
        broadcasts.compactMap { message in
            guard case .conversationLiveText(let liveText) = message else { return nil }
            return liveText
        }
    }

    func removeAllBroadcasts() {
        broadcasts.removeAll()
    }

    func reportReady(port: UInt16) {
        onListenerReady?(port)
    }

    func reportFailure(_ failure: RemoteAccessListenerFailure = .unavailable) {
        onListenerFailed?(failure)
    }

    func reportWebSocketCounts(total: Int, native: Int) {
        nativeClientCount = native
        onWebSocketCountsChanged?(RemoteAccessWebSocketCounts(total: total, native: native))
    }
}

extension RemoteAccessServiceSafetyTests {
    @MainActor
    @Test func claudeQuestionAnswerHoursLaterUsesExactPendingEpochAndWritePolicyWithoutTerminalInput() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .working)
        defer { fixture.removeRuntimeFiles(); fixture.sessionRuntimeStore.reset() }
        #expect(fixture.confirmCurrentLaunchBinding())
        let questions = [RemoteInteractionQuestion(id: "q0", header: "Choice", question: "Choose a color",
            options: [.init(id: "q0:o0", label: "Blue"), .init(id: "q0:o1", label: "Green")])]
        let responseID = UUID().uuidString
        let now = Date()
        let askedAt = now.addingTimeInterval(-2 * 60 * 60)
        func hook(_ phase: ClaudeQuestionHookRequest.Phase, name: ClaudeQuestionHookEvent.EventName) -> ClaudeQuestionHookRequest {
            .init(phase: phase, sessionID: fixture.sessionID, panelID: fixture.panelID,
                event: .init(eventName: name, nativeSessionID: fixture.resumeRecord.nativeSessionID,
                    promptID: "prompt", transcriptPath: fixture.resumeRecord.sessionFilePath,
                    providerCallID: name == .preToolUse ? "question-call" : nil, questions: questions, timestamp: askedAt),
                responseID: phase == .begin ? responseID : nil)
        }
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(hook(.observe, name: .preToolUse), at: askedAt).status == .observed)
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(hook(.begin, name: .permissionRequest), at: askedAt).status == .pending)
        let poll = ClaudeQuestionHookRequest(phase: .poll, sessionID: fixture.sessionID,
            panelID: fixture.panelID, responseID: responseID)
        // The phone has not connected yet, but the launch hook remains alive.
        for second in stride(from: 5, through: 2 * 60 * 60, by: 5) {
            #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(poll,
                at: askedAt.addingTimeInterval(Double(second))).status == .pending)
        }
        let snapshot = try #require(fixture.service.facadeConversationSnapshot(for: fixture.conversationID, at: now))
        let interaction = try #require(snapshot.pendingInteractions.first)
        #expect(interaction.responseID == responseID)
        #expect(snapshot.summary.presentationStatus == .needsApproval)
        let request = RemoteQuestionAnswerRequest(conversationID: fixture.conversationID, interactionID: interaction.id,
            responseID: responseID, expectedInputEpoch: interaction.inputEpoch, clientRequestID: "mobile",
            answers: [.init(questionID: "q0", selectedOptionIDs: ["q0:o0"])])
        let device = RemoteDeviceRecord(name: "Phone", scopes: [.read, .send], createdAt: now)
        var readOnlyDevice = device
        readOnlyDevice.scopes = [.read]
        #expect(fixture.service.performQuestionAnswer(request, device: readOnlyDevice) == .rejected(reason: .sendScopeDenied))
        fixture.service.setSessionWriteEnabled(false, for: fixture.conversationID)
        #expect(fixture.service.performQuestionAnswer(request, device: device) == .rejected(reason: .sessionWritesDisabled))
        fixture.service.setSessionWriteEnabled(true, for: fixture.conversationID)
        var stale = request
        stale.expectedInputEpoch = .init(bindingID: UUID(), counter: 99)
        #expect(fixture.service.performQuestionAnswer(stale, device: device) == .rejected(reason: .epochMismatch))
        // Exercise the actual native authorization -> service -> broker bridge.
        let originalOrigin = fixture.service.tailnetOrigin
        defer { fixture.service.tailnetOrigin = originalOrigin }
        fixture.service.tailnetOrigin = "https://question-test.ts.net"
        fixture.service.issueNativePairingOffer(at: now)
        let offer = try #require(fixture.service.currentNativePairingOffer)
        let exchange = RemoteGatewayNativePairingExchangeRequest(deviceName: "Question Phone",
            offerID: offer.id, secret: offer.qrPayload.secret)
        guard case .respond(let pairingResponse) = fixture.gatewayHandler.handle(.init(method: "POST",
            path: "/v1/native-pairing/exchange", headers: ["tailscale-user-login": "owner@example.com"],
            body: try ConversationEventCoding.makeEncoder().encode(exchange)), at: now) else {
            Issue.record("Expected native pairing response")
            return
        }
        #expect(pairingResponse.status == 200)
        let pairing = try ConversationEventCoding.makeDecoder().decode(RemoteGatewayNativePairingExchangeResponse.self, from: pairingResponse.body)
        let gatewayRequest = RemoteGatewayHTTPRequest(method: "POST", path: "/api/conversation.question.answer",
            headers: ["authorization": "Bearer \(pairing.credential)", "tailscale-user-login": "owner@example.com"],
            body: try ConversationEventCoding.makeEncoder().encode(request))
        // Typing in the native modal must not use the free-form send draft gate.
        fixture.service.noteLocalInput(panelID: fixture.panelID)
        for expected in [RemoteQuestionAnswerResult.submitted, .duplicate] {
            guard case .respond(let response) = fixture.gatewayHandler.handle(gatewayRequest, at: now) else {
                Issue.record("Expected question answer response")
                return
            }
            #expect(response.status == 200)
            #expect(try ConversationEventCoding.makeDecoder().decode(RemoteQuestionAnswerResult.self, from: response.body) == expected)
        }
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(poll, at: now).answers == request.answers)
        let completed = ClaudeQuestionHookRequest(phase: .observe, sessionID: fixture.sessionID, panelID: fixture.panelID,
            event: .init(eventName: .postToolUse, nativeSessionID: fixture.resumeRecord.nativeSessionID,
                promptID: "prompt", transcriptPath: fixture.resumeRecord.sessionFilePath, providerCallID: "question-call",
                answers: ["Choose a color": "Blue"], timestamp: now.addingTimeInterval(1)))
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(completed, at: now.addingTimeInterval(1)).status == .observed)
        let finished = try #require(fixture.service.facadeConversationSnapshot(for: fixture.conversationID, at: now.addingTimeInterval(1)))
        #expect(finished.pendingInteractions.isEmpty)
        let feed = try #require(fixture.sessionRuntimeStore.providerConversationFeed(managedSessionID: fixture.sessionID))
        guard case .transcript(.interactionResolved(let resolution)) = try #require(feed.observations.last).payload else {
            Issue.record("Expected accepted answers in provider feed")
            return
        }
        #expect(resolution.answers == request.answers)
    }
}

// MARK: - Queue, steer, and stop

extension RemoteAccessServiceSafetyTests {
    private static func codexLine(_ payload: String, at timestamp: String) -> Data {
        Data((#"{"timestamp":"\#(timestamp)","type":"event_msg","payload":\#(payload)}"# + "\n").utf8)
    }

    private static func claudeUserLine(_ text: String, id: String, at timestamp: Date = .now) throws -> Data {
        try claudeLine([
            "type": "user", "uuid": id, "promptId": id,
            "message": ["role": "user", "content": text], "origin": ["kind": "human"],
        ], at: timestamp)
    }

    private static func claudeSteerLines(_ text: String, id: String) throws -> Data {
        var data = try claudeLine(["type": "queue-operation", "operation": "enqueue", "content": text])
        data.append(try claudeLine([
            "type": "queue-operation", "operation": "remove", "reason": "absorbed_mid_turn",
            "content": text, "commandUuid": id, "deliveryId": "delivery-\(id)",
        ]))
        data.append(try claudeLine([
            "type": "attachment", "uuid": "attachment-\(id)",
            "attachment": [
                "type": "queued_command", "prompt": text, "source_uuid": id,
                "delivery_id": "delivery-\(id)", "commandMode": "prompt",
                "origin": ["kind": "human"], "humanTurn": true,
            ],
        ]))
        return data
    }

    private static func claudeLine(_ fields: [String: Any], at timestamp: Date = .now) throws -> Data {
        var record = fields
        record["timestamp"] = timestamp.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        var data = try JSONSerialization.data(withJSONObject: record)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    @MainActor
    private static func waitForReceipt(
        _ clientRequestID: String, mode: RemoteMessageDeliveryMode?, in fixture: RemoteBootstrapFixture,
        afterUnconfirmedReceipt: Bool = false
    ) async throws {
        await SessionRuntimeStoreTestSupport.waitUntil {
            guard case .page(let page) = fixture.service.facadeConversationEvents(
                for: fixture.conversationID, after: nil, limit: 100
            ) else { return false }
            return page.events.contains { event in
                guard case .userMessage(let payload) = event.payload else { return false }
                return payload.clientRequestID == clientRequestID
            }
        }
        guard case .page(let page) = fixture.service.facadeConversationEvents(
            for: fixture.conversationID, after: nil, limit: 100
        ) else {
            Issue.record("Expected a send receipt")
            return
        }
        let receipts = page.events.compactMap { event -> ConversationUserMessagePayload? in
            guard case .userMessage(let payload) = event.payload,
                  payload.clientRequestID == clientRequestID else { return nil }
            return payload
        }
        #expect(receipts.count == 1)
        #expect(receipts.first?.origin == .remote)
        #expect(receipts.first?.deliveryMode == mode)
        #expect(page.events.contains { event in
            guard case .sendDeliveryUnconfirmed(let payload) = event.payload else { return false }
            return payload.clientRequestID == clientRequestID
        } == afterUnconfirmedReceipt)
    }

    @MainActor
    private static func waitForSummary(
        _ fixture: RemoteBootstrapFixture,
        _ predicate: (RemoteConversationSummary) -> Bool
    ) async throws -> RemoteConversationSummary {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let summary = fixture.summary
            if predicate(summary) { return summary }
            try await Task.sleep(for: .milliseconds(20))
        }
        return fixture.summary
    }

    @MainActor
    @Test func remoteStopKeepsHookTrackedStatusUntilCodexConfirmsAbort() async throws {
        let fixture = try RemoteBootstrapFixture(
            statusKind: .working,
            codexStatusTrackingSource: .hooks,
            pairNativeDevice: true
        )
        let planner = ManagedAgentLaunchPlanner(
            store: fixture.store,
            sessionRuntimeStore: fixture.sessionRuntimeStore,
            cliExecutablePathProvider: { nil },
            socketPathProvider: { "/tmp/toastty-unused.sock" },
            readVisibleText: { _ in nil },
            promptState: { _ in .idleAtPrompt }
        )
        defer { withExtendedLifetime(planner) { fixture.removeRuntimeFiles() } }
        #expect(fixture.confirmCurrentLaunchBinding())
        #expect(fixture.sessionRuntimeStore.handleCodexHookEvent(
            sessionID: fixture.sessionID,
            event: CodexHookEvent(
                hookEventName: "UserPromptSubmit",
                threadID: fixture.resumeRecord.nativeSessionID,
                turnID: "turn-1",
                promptFingerprint: nil,
                status: SessionStatus(kind: .working, summary: "Working"),
                nativeSessionID: nil,
                sessionFilePath: nil,
                cwd: nil
            ),
            at: fixture.confirmedAt
        ))
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        var canDeliver = false
        var interrupts = 0
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            delivered.append(text)
            return true
        }
        let targetPanelID = fixture.panelID
        fixture.terminalRuntimeRegistry.setAutomationSendInterruptHandlerForTesting { panelID in
            #expect(panelID == targetPanelID)
            interrupts += 1
            return canDeliver
        }
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"task_started","turn_id":"turn-1"}"#,
            at: "2026-08-07T10:00:05.000Z"
        ))
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch != nil }
        let turnEpoch = try #require(working.inputControl?.turnEpoch)
        #expect(working.presentationStatus == .working)
        let queued = RemoteMessageSendRequest(
            conversationID: fixture.conversationID,
            clientRequestID: "after-stop",
            expectedInputEpoch: turnEpoch,
            text: "Continue after review",
            deliveryMode: .queue
        )
        #expect(fixture.service.lastRemoteUserInputAt(panelID: fixture.panelID) == nil)
        #expect(fixture.service.performRemoteSend(queued, device: device) == .queued(position: 1))
        // A queued message is the phone user's input from when it was queued.
        let queuedAt = try #require(fixture.service.lastRemoteUserInputAt(panelID: fixture.panelID))

        // A stale request and an unavailable terminal must keep both sidebars working.
        #expect(fixture.service.performRemoteInterrupt(
            .init(conversationID: fixture.conversationID, expectedTurnEpoch: turnEpoch.next()), device: device
        ) == .rejected(reason: .turnMismatch))
        #expect(interrupts == 0)
        let request = RemoteConversationInterruptRequest(
            conversationID: fixture.conversationID, expectedTurnEpoch: turnEpoch
        )
        #expect(fixture.service.performRemoteInterrupt(request, device: device) == .rejected(reason: .surfaceUnavailable))
        #expect(fixture.sessionRuntimeStore.panelStatus(for: fixture.panelID)?.status.kind == .working)
        #expect(fixture.summary.presentationStatus == .working)
        #expect(fixture.summary.inputControl?.isQueuePaused == false)

        // Delivery pauses the queue at once. Codex still owns the turn status.
        canDeliver = true
        fixture.server.removeAllBroadcasts()
        #expect(fixture.service.performRemoteInterrupt(request, device: device) == .accepted)
        #expect(interrupts == 2)
        // The stop is the phone user's input too.
        #expect(try #require(fixture.service.lastRemoteUserInputAt(panelID: fixture.panelID)) > queuedAt)
        #expect(fixture.sessionRuntimeStore.panelStatus(for: fixture.panelID)?.status.kind == .working)
        #expect(fixture.summary.presentationStatus == .working)
        #expect(fixture.summary.inputControl?.isQueuePaused == true)
        #expect(delivered.isEmpty)
        let broadcast = try #require(fixture.server.sessionListSnapshots.last?.conversations.first {
            $0.conversationID == fixture.conversationID
        })
        #expect(broadcast.presentationStatus == .working)
        #expect(broadcast.inputControl?.isQueuePaused == true)

        // The provider confirms the abort and opens the prompt. Stop must still
        // hold the queued message after the shared session becomes idle.
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"turn_aborted","turn_id":"turn-1"}"#,
            at: "2026-08-07T10:00:06.000Z"
        ))
        let stopped = try await Self.waitForSummary(fixture) {
            $0.inputAvailability.allowsRemoteSend && $0.presentationStatus == .idle
        }
        #expect(stopped.inputAvailability.allowsRemoteSend)
        #expect(stopped.presentationStatus == .idle)
        #expect(stopped.statusDetail == "Ready for prompt")
        #expect(stopped.inputControl?.isQueuePaused == true)
        #expect(stopped.inputControl?.queuedMessages.map(\.clientRequestID) == ["after-stop"])
        #expect(delivered.isEmpty)

        // Provider status remains authoritative when the agent starts work again.
        fixture.sessionRuntimeStore.updateStatus(
            sessionID: fixture.sessionID,
            status: SessionStatus(kind: .working, summary: "Working", detail: "New prompt"),
            at: .now
        )
        #expect(fixture.sessionRuntimeStore.panelStatus(for: fixture.panelID)?.status.kind == .working)
        #expect(fixture.summary.presentationStatus == .working)
    }

    @MainActor
    @Test(arguments: [AgentKind.codex, .claude], [TerminalLocalInputKind.key, .controlC])
    func queuedSendWaitsForTheNextPromptAndSteerTypesIntoTheRunningTurn(
        agent: AgentKind, localInput: TerminalLocalInputKind
    ) async throws {
        let fixture = try RemoteBootstrapFixture(agent: agent, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        var delivered: [String] = []
        var interrupts = 0
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, submit, _, _ in
            #expect(submit)
            delivered.append(text)
            return true
        }
        fixture.terminalRuntimeRegistry.setAutomationSendInterruptHandlerForTesting { _ in
            interrupts += 1
            return true
        }
        // Queued delivery re-reads the device from the store, so the paired
        // record stands in for the phone.
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        guard case .openPrompt = fixture.summary.inputAvailability else {
            Issue.record("Expected the bootstrapped prompt")
            return
        }
        let idleControl = try #require(fixture.summary.inputControl)
        #expect(idleControl.canQueue)
        #expect(idleControl.turnEpoch == nil)
        #expect(idleControl.canSteer == false)
        #expect(idleControl.canInterrupt == false)

        // Claude's hooks publish lifecycle observations through the managed
        // feed; its transcript has no authoritative turn-end record.
        func observeClaude(_ payload: ProviderObservationPayload, fingerprint: String, offset: TimeInterval) {
            #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
                managedSessionID: fixture.sessionID,
                provider: .claude,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: "claude-queue-steer",
                observation: ProviderTranscriptObservation(
                    timestamp: fixture.confirmedAt.addingTimeInterval(offset),
                    fingerprint: fingerprint,
                    payload: payload
                )
            ))
        }

        // The Mac user starts a turn: the provider reports it under the
        // consumed prompt's epoch.
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        if agent == .claude {
            #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
                managedSessionID: fixture.sessionID,
                provider: .claude,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: "claude-queue-steer",
                at: fixture.confirmedAt
            ))
            observeClaude(.transcript(.userMessage(.init(text: "Fix the flicker"))), fingerprint: "user-1", offset: 1)
            observeClaude(.turnStarted(turnID: "turn-1"), fingerprint: "start-1", offset: 1.1)
        } else {
            try transcript.write(contentsOf: Self.codexLine(
                #"{"type":"user_message","message":"Fix the flicker","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#,
                at: "2026-08-07T10:00:05.000Z"
            ))
            try transcript.write(contentsOf: Self.codexLine(
                #"{"type":"task_started","turn_id":"turn-1","started_at":1786000805,"model_context_window":258400,"collaboration_mode_kind":"default"}"#,
                at: "2026-08-07T10:00:05.100Z"
            ))
        }
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch != nil }
        let turnEpoch = try #require(working.inputControl?.turnEpoch)
        #expect(working.state == .working)
        #expect(working.inputControl?.canSteer == true)
        #expect(working.inputControl?.canInterrupt == true)

        if agent == .claude {
            // A permission prompt must never receive Steer text or Enter.
            observeClaude(.interactionPresented(.init(
                kind: .permission, providerCallID: "approval-1", prompt: "Run the command?"
            )), fingerprint: "approval-1", offset: 1.2)
            let awaitingApproval = try await Self.waitForSummary(fixture) {
                $0.inputControl?.turnEpoch == nil
            }
            guard case .pendingInteraction? = fixture.service.inputAvailability(
                panelID: fixture.panelID, sessionID: fixture.sessionID
            ) else {
                Issue.record("Expected the pending interaction for the current session")
                return
            }
            #expect(fixture.service.inputAvailability(panelID: fixture.panelID, sessionID: "previous-session") == nil)
            #expect(awaitingApproval.inputControl?.canSteer == false)
            #expect(fixture.service.performRemoteSend(.init(
                conversationID: fixture.conversationID, clientRequestID: "steer-during-approval",
                expectedInputEpoch: turnEpoch, text: "Use 300 ms", deliveryMode: .steer
            ), device: device) == .rejected(reason: .notWorking))
            #expect(delivered.isEmpty)
            // Answering the modal from the keyboard does not mark the turn's
            // composer as a draft. The turn's input epoch is closed here.
            fixture.terminalRuntimeRegistry.bind(sessionLifecycleTracker: fixture.sessionRuntimeStore)
            fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID, kind: .key)
            #expect(fixture.sessionRuntimeStore.lastUserInputAt(panelID: fixture.panelID) != nil)
            observeClaude(.transcript(.toolFinished(.init(callID: "approval-1"))),
                          fingerprint: "approval-resolved", offset: 1.3)
            let resumed = try await Self.waitForSummary(fixture) {
                $0.inputControl?.canSteer == true
            }
            #expect(resumed.inputControl?.turnEpoch == turnEpoch)
        }

        // Queue: held, listed, not typed.
        let queued = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "queued-1",
            expectedInputEpoch: turnEpoch, text: "Also add a UI test", deliveryMode: .queue
        )
        #expect(fixture.service.performRemoteSend(queued, device: device) == .queued(position: 1))
        #expect(fixture.service.performRemoteSend(queued, device: device) == .duplicate)
        #expect(fixture.summary.inputControl?.queuedMessages.map(\.clientRequestID) == ["queued-1"])
        #expect(delivered.isEmpty)
        var stale = queued
        stale.clientRequestID = "stale-binding"
        stale.expectedInputEpoch = RemoteInputEpoch(bindingID: UUID(), counter: 1)
        #expect(fixture.service.performRemoteSend(stale, device: device) == .rejected(reason: .turnMismatch))

        // Steer: typed into the running turn now, prompt still closed.
        let steer = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "steer-1",
            expectedInputEpoch: turnEpoch, text: "Use 300 ms", deliveryMode: .steer
        )
        #expect(fixture.service.performRemoteSend(steer, device: device) == .accepted(epoch: turnEpoch))
        #expect(fixture.service.performRemoteSend(steer, device: device) == .duplicate)
        #expect(delivered == ["Use 300 ms"])
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
        if agent == .claude {
            try transcript.write(contentsOf: Self.claudeSteerLines(steer.text, id: "steer-echo"))
            try await Self.waitForReceipt(steer.clientRequestID, mode: .steer, in: fixture)
            guard case .page(let page) = fixture.service.facadeConversationEvents(
                for: fixture.conversationID, after: nil, limit: 100
            ) else {
                Issue.record("Expected Claude's Steer receipt")
                return
            }
            #expect(page.events.contains { event in
                guard case .userMessage(let payload) = event.payload else { return false }
                return payload.clientRequestID == steer.clientRequestID
                    && payload.origin == .remote && payload.deliveryMode == .steer
            })
            #expect(fixture.summary.inputControl?.turnEpoch == turnEpoch)
            #expect(fixture.summary.inputControl?.queuedMessages.count == 1)
        }
        var wrongTurn = steer
        wrongTurn.clientRequestID = "steer-2"
        wrongTurn.expectedInputEpoch = turnEpoch.next()
        #expect(fixture.service.performRemoteSend(wrongTurn, device: device) == .rejected(reason: .turnMismatch))

        // A key during a running turn, including Ctrl+C, must keep draft
        // protection because it does not prove that the composer is empty.
        fixture.terminalRuntimeRegistry.handleLocalInput(for: fixture.panelID, kind: localInput)
        let touched = try await Self.waitForSummary(fixture) { $0.inputControl?.canSteer == false }
        #expect(touched.inputControl?.canSteer == false)
        #expect(touched.inputControl?.canInterrupt == true)
        var steerAfterTyping = steer
        steerAfterTyping.clientRequestID = "steer-3"
        #expect(fixture.service.performRemoteSend(steerAfterTyping, device: device) == .rejected(reason: .steerUnavailable))

        // Stop: Escape reaches the terminal and the queue holds.
        #expect(fixture.service.performRemoteInterrupt(
            .init(conversationID: fixture.conversationID, expectedTurnEpoch: turnEpoch.next()), device: device
        ) == .rejected(reason: .turnMismatch))
        #expect(fixture.service.performRemoteInterrupt(
            .init(conversationID: fixture.conversationID, expectedTurnEpoch: turnEpoch), device: device
        ) == .accepted)
        #expect(interrupts == 1)
        #expect(fixture.summary.inputControl?.isQueuePaused == true)
        #expect(fixture.service.performQueueUpdate(
            .init(conversationID: fixture.conversationID, action: .resume), device: device
        ) == .updated)
        #expect(fixture.summary.inputControl?.isQueuePaused == false)
        let lastPhoneActionAt = try #require(fixture.service.lastRemoteUserInputAt(panelID: fixture.panelID))

        // The Mac user submitted their typing, then the turn ends: the next
        // prompt opens and the queued message is typed, once, as a prompt.
        if agent == .claude {
            try transcript.write(contentsOf: Self.claudeSteerLines("typed on the mac", id: "mac-mid-turn"))
            await SessionRuntimeStoreTestSupport.waitUntil {
                guard case .page(let page) = fixture.service.facadeConversationEvents(
                    for: fixture.conversationID, after: nil, limit: 100
                ) else { return false }
                return page.events.contains { event in
                    guard case .userMessage(let payload) = event.payload else { return false }
                    return payload.text == "typed on the mac" && payload.clientRequestID == nil
                }
            }
            #expect(fixture.summary.inputControl?.turnEpoch == turnEpoch)
            observeClaude(.turnEnded(turnID: "turn-1", reason: .completed), fingerprint: "end-1", offset: 3)
        } else {
            try transcript.write(contentsOf: Self.codexLine(
                #"{"type":"user_message","message":"typed on the mac","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#,
                at: "2026-08-07T10:00:06.000Z"
            ))
            try transcript.write(contentsOf: Self.codexLine(
                #"{"type":"task_complete","turn_id":"turn-1","last_agent_message":"Done.","started_at":1786000805,"completed_at":1786000821,"duration_ms":16000}"#,
                at: "2026-08-07T10:00:21.000Z"
            ))
        }
        let drained = try await Self.waitForSummary(fixture) { $0.inputControl?.queuedMessages.isEmpty == true }
        #expect(drained.inputControl?.queuedMessages.isEmpty == true)
        #expect(delivered == ["Use 300 ms", "Also add a UI test"])
        // Toastty typed the queued message; the phone user did nothing new.
        #expect(fixture.service.lastRemoteUserInputAt(panelID: fixture.panelID) == lastPhoneActionAt)
        // Delivery consumed the prompt, so nothing else can type until the
        // provider opens the next one.
        #expect(drained.inputAvailability.allowsRemoteSend == false)
        #expect(fixture.service.performRemoteSend(queued, device: device) == .duplicate)
        if agent == .claude {
            try transcript.write(contentsOf: Self.claudeUserLine(queued.text, id: "queued-echo"))
            try await Self.waitForReceipt(queued.clientRequestID, mode: .queue, in: fixture)
            observeClaude(.turnEnded(turnID: "queued-turn", reason: .completed), fingerprint: "queued-end", offset: 4)
            let reopened = try await Self.waitForSummary(fixture) { $0.inputAvailability.allowsRemoteSend }
            guard case .openPrompt(let epoch) = reopened.inputAvailability else {
                Issue.record("Expected prompt after the queued turn")
                return
            }
            let direct = RemoteMessageSendRequest(
                conversationID: fixture.conversationID, clientRequestID: "direct-after-queue",
                expectedInputEpoch: epoch, text: "One more message — with “quotes”\n\nand a second paragraph"
            )
            #expect(fixture.service.performRemoteSend(direct, device: device).isAccepted)
            // Claude Code records a long paste inside id-matched tags.
            let pasted = "\n\n<pasted_content id=\"c961\">\n\(direct.text)\n</pasted_content id=\"c961\">\n"
            try transcript.write(contentsOf: Self.claudeUserLine(pasted, id: "direct-echo"))
            try await Self.waitForReceipt(direct.clientRequestID, mode: nil, in: fixture)
        }
    }

    /// The phone steers by default while the agent works, so a message with
    /// attachments steers too: the Mac stages the files and types the text
    /// with their paths into the running turn.
    @MainActor
    @Test func attachmentSteerTypesTextAndStagedPathsIntoTheRunningTurn() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .codex, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, submit, panelID, _ in
            #expect(panelID == fixture.panelID)
            #expect(submit)
            delivered.append(text)
            return true
        }
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        try transcript.seekToEnd()
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"user_message","message":"Fix the flicker","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#,
            at: "2026-08-07T10:00:05.000Z"
        ))
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"task_started","turn_id":"turn-1","started_at":1786000805,"model_context_window":258400,"collaboration_mode_kind":"default"}"#,
            at: "2026-08-07T10:00:05.100Z"
        ))
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.canSteer == true }
        let turnEpoch = try #require(working.inputControl?.turnEpoch)

        let attachment = RemoteMessageAttachment(filename: "trace.txt", data: Data("frame timings".utf8))
        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "steer-attachment",
            expectedInputEpoch: turnEpoch, text: "Match this trace", attachments: [attachment], deliveryMode: .steer
        )
        let http = RemoteGatewayHTTPRequest(method: "POST", path: RemoteAttachmentPolicy.sendPath,
            headers: ["authorization": "Bearer \(try #require(fixture.nativeCredential))", "tailscale-user-login": "owner@example.com"],
            body: try JSONEncoder().encode(request))
        guard case .deferredAttachments(let deviceID, let body) = fixture.gatewayHandler.handle(http, at: Date()) else {
            Issue.record("Expected the attachment send route")
            return
        }
        let response = await fixture.gatewayHandler.resolveAttachments(deviceID: deviceID, body: body)
        #expect(try JSONDecoder().decode(RemoteMessageSendResult.self, from: response.body) == .accepted(epoch: turnEpoch))

        let directory = try #require(
            try FileManager.default.contentsOfDirectory(at: fixture.attachmentRoot, includingPropertiesForKeys: nil).first
        )
        let file = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        #expect(try Data(contentsOf: file) == attachment.data)
        let deliveredFile = fixture.attachmentRoot
            .appendingPathComponent(directory.lastPathComponent)
            .appendingPathComponent(file.lastPathComponent)
        #expect(delivered == [
            "Match this trace\n\nRead the following files attached to this message on this Mac:\n`" + deliveredFile.path + "`",
        ])
        // A steer joins the running turn; it does not open or consume a prompt.
        #expect(fixture.summary.inputControl?.turnEpoch == turnEpoch)
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
    }

    @MainActor
    @Test func claudeSteerStartingTheNextTurnKeepsToasttyQueueHeld() async throws {
        let fixture = try RemoteBootstrapFixture(
            agent: .claude, claudePromptStabilizationDelay: .milliseconds(40), pairNativeDevice: true
        )
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, submit, _, _ in
            #expect(submit)
            delivered.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        #expect(fixture.sessionRuntimeStore.resetProviderConversationFeed(
            managedSessionID: fixture.sessionID, provider: .claude,
            nativeSessionID: fixture.resumeRecord.nativeSessionID,
            snapshotID: "claude-steer-next-turn", at: fixture.confirmedAt
        ))
        func observe(_ payload: ProviderObservationPayload, fingerprint: String, offset: TimeInterval) {
            #expect(fixture.sessionRuntimeStore.ingestProviderConversationObservation(
                managedSessionID: fixture.sessionID, provider: .claude,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: "claude-steer-next-turn",
                observation: .init(timestamp: fixture.confirmedAt.addingTimeInterval(offset),
                                   fingerprint: fingerprint, payload: payload)
            ))
        }
        observe(.transcript(.userMessage(.init(text: "Original task"))), fingerprint: "first-user", offset: 1)
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch != nil }
        let firstTurn = try #require(working.inputControl?.turnEpoch)
        let queued = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "queued-next",
            expectedInputEpoch: firstTurn, text: "Next queued task", deliveryMode: .queue
        )
        #expect(fixture.service.performRemoteSend(queued, device: device) == .queued(position: 1))
        let steer = RemoteMessageSendRequest(
            conversationID: fixture.conversationID, clientRequestID: "steer-next",
            expectedInputEpoch: firstTurn, text: "Correction", deliveryMode: .steer
        )
        #expect(fixture.service.performRemoteSend(steer, device: device) == .accepted(epoch: firstTurn))

        // Claude may read a Steer only after its original turn ends. That
        // next turn must cancel the old prompt-opening delay and hold Queue.
        observe(.turnEnded(turnID: "turn-1", reason: .completed), fingerprint: "first-end", offset: 2)
        observe(.transcript(.userMessage(.init(text: steer.text))), fingerprint: "steer-user", offset: 2.1)
        let nextTurn = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch == firstTurn.next() }
        #expect(nextTurn.inputControl?.turnEpoch == firstTurn.next())
        try await Task.sleep(for: .milliseconds(80))
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)
        #expect(fixture.summary.inputControl?.queuedMessages.map(\.clientRequestID) == [queued.clientRequestID])
        #expect(delivered == [steer.text])

        observe(.turnEnded(turnID: "turn-2", reason: .completed), fingerprint: "second-end", offset: 3)
        let drained = try await Self.waitForSummary(fixture) { $0.inputControl?.queuedMessages.isEmpty == true }
        #expect(drained.inputControl?.queuedMessages.isEmpty == true)
        #expect(delivered == [steer.text, queued.text])
    }

    /// The Mac removes an upload 7 days after it arrived. An upload that a
    /// queued message names stays until the message leaves the queue: a
    /// sent one's files then stay 7 days more for the agent, and a removed
    /// one's files go at once.
    @MainActor
    @Test func anUploadStaysWhileAQueuedMessageNamesIt() async throws {
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            delivered.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"user_message","message":"Go","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#,
            at: "2026-08-07T10:00:05.000Z"
        ))
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch != nil }
        let turnEpoch = try #require(working.inputControl?.turnEpoch)

        let fileManager = FileManager.default
        func uploads() throws -> Set<String> {
            Set(try fileManager.contentsOfDirectory(atPath: fixture.attachmentRoot.path))
        }
        /// Queues a message with a file, as the phone does, and returns the
        /// folder of its upload. Each upload also removes the old ones.
        func queue(_ id: String) async throws -> String {
            let before = try uploads()
            let request = RemoteMessageSendRequest(
                conversationID: fixture.conversationID, clientRequestID: id, expectedInputEpoch: turnEpoch,
                text: "Read \(id)", attachments: [.init(filename: "\(id).txt", data: Data(id.utf8))], deliveryMode: .queue
            )
            let http = RemoteGatewayHTTPRequest(
                method: "POST", path: RemoteAttachmentPolicy.sendPath,
                headers: [
                    "authorization": "Bearer \(try #require(fixture.nativeCredential))",
                    "tailscale-user-login": "owner@example.com",
                ],
                body: try JSONEncoder().encode(request)
            )
            guard case .deferredAttachments(let deviceID, let body) = fixture.gatewayHandler.handle(http, at: Date()) else {
                throw CocoaError(.coderInvalidValue)
            }
            let response = await fixture.gatewayHandler.resolveAttachments(deviceID: deviceID, body: body)
            guard case .queued = try JSONDecoder().decode(RemoteMessageSendResult.self, from: response.body) else {
                throw CocoaError(.coderInvalidValue)
            }
            return try #require(try uploads().subtracting(before).first)
        }
        /// More than 7 days pass for an upload.
        func age(_ upload: String) throws {
            try fileManager.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-RemoteMessageAttachmentStore.retention - 60)],
                ofItemAtPath: fixture.attachmentRoot.appendingPathComponent(upload).path
            )
        }

        // Removed from the queue: the upload goes at once, also an old one.
        let sent = try await queue("sent")
        let removed = try await queue("removed")
        try age(sent)
        try age(removed)
        let waiting = try await queue("waiting")
        #expect(try uploads() == [sent, removed, waiting])
        #expect(fixture.service.performQueueUpdate(
            .init(conversationID: fixture.conversationID, action: .remove, clientRequestID: "removed"), device: device
        ) == .updated)
        await SessionRuntimeStoreTestSupport.waitUntil { (try? uploads()) == [sent, waiting] }
        #expect(try uploads() == [sent, waiting])

        // Sent after more than 7 days: the agent gets the file, and the
        // next sweep leaves it time to read it.
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"task_complete","turn_id":"turn-1","last_agent_message":"Done.","started_at":1786000805,"completed_at":1786000821,"duration_ms":16000}"#,
            at: "2026-08-07T10:00:21.000Z"
        ))
        _ = try await Self.waitForSummary(fixture) { $0.inputControl?.queuedMessages.count == 1 }
        #expect(delivered.count == 1)
        let text = try #require(delivered.first)
        let directory = fixture.attachmentRoot.appendingPathComponent(sent)
        let file = try #require(try fileManager.contentsOfDirectory(atPath: directory.path).first)
        #expect(text.contains(directory.appendingPathComponent(file).path))
        #expect(try Data(contentsOf: directory.appendingPathComponent(file)) == Data("sent".utf8))
        let last = try await queue("last")
        #expect(try uploads() == [sent, waiting, last])

        // 7 days after it was sent, no queued message names it: it goes.
        try age(sent)
        try age(waiting)
        let newest = try await queue("newest")
        #expect(try uploads() == [waiting, last, newest])
    }

    /// The user turned off replies from the phone for a session while a
    /// message waited there. Toastty refuses the message at the next prompt
    /// and deletes its upload at once. The upload of a message that waits in
    /// another session stays, also when both have the same request ID.
    @MainActor
    @Test func aRefusedMessageDeletesOnlyItsOwnUpload() async throws {
        let fixture = try LocalConversationFixture(addsSecondAgentPanel: true, pairsNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        let delivered = fixture.captureDeliveredText()
        fixture.enableGateway()
        let otherPanelID = try #require(fixture.secondPanelID)
        let otherTranscript = URL(filePath: fixture.runtimeHome + "-other-transcript.jsonl")
        try Data().write(to: otherTranscript)
        defer { try? FileManager.default.removeItem(at: otherTranscript) }
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: otherPanelID, resumeRecord: ManagedAgentResumeRecord(
            agent: .codex, nativeSessionID: "native-\(UUID().uuidString)", sessionFilePath: otherTranscript.path,
            cwd: "/repo", capturedAt: fixture.confirmedAt
        ))))
        let refusing = try #require(fixture.conversationID(ofPanel: fixture.panelID))
        let other = try #require(fixture.conversationID(ofPanel: otherPanelID))
        func control(_ id: RemoteConversationID) -> RemoteConversationInputControl? {
            fixture.service.facadeSessionList(at: .now).conversations.first { $0.conversationID == id }?.inputControl
        }

        // Both agents work.
        #expect(fixture.confirmCurrentLaunchBinding())
        let turn = Self.codexLine(
            #"{"type":"user_message","message":"Go","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#,
            at: "2026-08-07T10:00:05.000Z"
        )
        try fixture.appendToTranscript(turn)
        try turn.write(to: otherTranscript)
        await SessionRuntimeStoreTestSupport.waitUntil {
            control(refusing)?.turnEpoch != nil && control(other)?.turnEpoch != nil
        }

        let root = fixture.service.attachmentStoreDirectoryURL
        func uploads() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) }
        func queue(in conversationID: RemoteConversationID, text: String) async throws {
            let result = try await fixture.gatewaySendWithAttachments(RemoteMessageSendRequest(
                conversationID: conversationID, clientRequestID: "phone-1",
                expectedInputEpoch: try #require(control(conversationID)?.turnEpoch), text: text,
                attachments: [.init(filename: "note.txt", data: Data(text.utf8))], deliveryMode: .queue
            ), credential: fixture.nativeCredential)
            #expect(result == .queued(position: 1))
        }
        try await queue(in: refusing, text: "Refused")
        let refused = try uploads()
        try await queue(in: other, text: "Waiting")
        let waiting = try uploads().subtracting(refused)
        #expect(refused.count == 1)
        #expect(waiting.count == 1)

        fixture.service.setSessionWriteEnabled(false, for: refusing)
        try fixture.appendToTranscript(Self.codexLine(
            #"{"type":"task_complete","turn_id":"turn-1","last_agent_message":"Done.","started_at":1786000805,"completed_at":1786000821,"duration_ms":16000}"#,
            at: "2026-08-07T10:00:21.000Z"
        ))
        await SessionRuntimeStoreTestSupport.waitUntil { control(refusing)?.queuedMessages.isEmpty == true }
        #expect(control(refusing)?.queuedMessages.isEmpty == true)
        #expect(delivered.texts.isEmpty)
        await SessionRuntimeStoreTestSupport.waitUntil { (try? uploads().isDisjoint(with: refused)) == true }
        #expect(try uploads() == waiting)
        #expect(control(other)?.queuedMessages.map(\.clientRequestID) == ["phone-1"])
        let file = try #require(try FileManager.default.subpathsOfDirectory(atPath: root.path).first { $0.hasSuffix(".txt") })
        #expect(try Data(contentsOf: root.appendingPathComponent(file)) == Data("Waiting".utf8))
    }

    @MainActor
    @Test func queuedMessagesAreRemovableAndExpireWithTheirBinding() async throws {
        let fixture = try RemoteBootstrapFixture(pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        #expect(fixture.confirmCurrentLaunchBinding())
        var delivered: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            delivered.append(text)
            return true
        }
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"user_message","message":"Go","images":[],"local_images":[],"audio":[],"local_audio":[],"text_elements":[]}"#,
            at: "2026-08-07T10:00:05.000Z"
        ))
        let working = try await Self.waitForSummary(fixture) { $0.inputControl?.turnEpoch != nil }
        let turnEpoch = try #require(working.inputControl?.turnEpoch)

        for index in 1...RemoteSendQueue.capacity {
            #expect(fixture.service.performRemoteSend(.init(
                conversationID: fixture.conversationID, clientRequestID: "q-\(index)",
                expectedInputEpoch: turnEpoch, text: "message \(index)", deliveryMode: .queue
            ), device: device) == .queued(position: index))
        }
        #expect(fixture.service.performRemoteSend(.init(
            conversationID: fixture.conversationID, clientRequestID: "q-overflow",
            expectedInputEpoch: turnEpoch, text: "too many", deliveryMode: .queue
        ), device: device) == .rejected(reason: .queueFull))

        fixture.server.removeAllBroadcasts()
        #expect(fixture.service.performQueueUpdate(
            .init(conversationID: fixture.conversationID, action: .remove, clientRequestID: "q-2"), device: device
        ) == .updated)
        #expect(fixture.service.performQueueUpdate(
            .init(conversationID: fixture.conversationID, action: .remove, clientRequestID: "q-2"), device: device
        ) == .unchanged)
        // The removing phone (and any other device) learns it will not be typed.
        #expect(fixture.server.broadcasts.contains { broadcast in
            guard case .conversationEvents(let page) = broadcast else { return false }
            return page.events.contains { event in
                guard case .sendDeliveryUnconfirmed(let payload) = event.payload else { return false }
                return payload.clientRequestID == "q-2"
            }
        })
        #expect(fixture.summary.inputControl?.queuedMessages.map(\.clientRequestID) == ["q-1", "q-3", "q-4", "q-5"])
        #expect(fixture.service.performRemoteSend(.init(
            conversationID: fixture.conversationID, clientRequestID: "q-2",
            expectedInputEpoch: turnEpoch, text: "message 2", deliveryMode: .queue
        ), device: device) == .duplicate)

        // A relaunched runtime is a different conversation to queued text.
        fixture.server.removeAllBroadcasts()
        try transcript.write(contentsOf: Self.codexLine(
            #"{"type":"task_complete","turn_id":"turn-1","last_agent_message":"Done.","started_at":1786000805,"completed_at":1786000821,"duration_ms":16000}"#,
            at: "2026-08-07T10:00:21.000Z"
        ))
        let afterPrompt = try await Self.waitForSummary(fixture) { $0.inputControl?.queuedMessages.count == 3 }
        #expect(delivered == ["message 1"])
        #expect(afterPrompt.inputControl?.queuedMessages.map(\.clientRequestID) == ["q-3", "q-4", "q-5"])
        // Delivery consumed the prompt; the next entry waits for the turn
        // the first one started to end.
        #expect(afterPrompt.inputAvailability.allowsRemoteSend == false)

        // The runtime moves to another provider file: a new binding. The
        // remaining entries expire and the phone hears each one was dropped.
        fixture.server.removeAllBroadcasts()
        var rebound = fixture.resumeRecord
        rebound.sessionFilePath = fixture.resumeRecord.sessionFilePath + ".resumed"
        try Data().write(to: URL(filePath: rebound.sessionFilePath))
        defer { try? FileManager.default.removeItem(atPath: rebound.sessionFilePath) }
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: rebound)))
        let expired = try await Self.waitForSummary(fixture) { $0.inputControl?.queuedMessages.isEmpty == true }
        #expect(expired.inputControl?.queuedMessages.isEmpty == true)
        #expect(delivered == ["message 1"])
        let droppedIDs = fixture.server.broadcasts.flatMap { broadcast -> [String] in
            guard case .conversationEvents(let page) = broadcast else { return [] }
            return page.events.compactMap { event in
                guard case .sendDeliveryUnconfirmed(let payload) = event.payload else { return nil }
                return payload.clientRequestID
            }
        }
        #expect(Set(droppedIDs) == ["q-3", "q-4", "q-5"])
    }
}

// MARK: - Direct sessions

/// A direct session whose agent is the test. It keeps each line that Toastty
/// writes for the agent, and the test gives the lines that the agent would
/// write. The real driver reads and makes the lines: `ClaudeStreamSession`,
/// or `CodexAppServerSession` for `codex: true`.
@MainActor
final class DirectSessionStandIn: DirectConversationSession {
    let panelID: UUID
    let sessionID: String
    private weak var service: RemoteAccessService?
    private var model: any DirectSessionDriver
    private(set) var written: [String] = []
    /// Takes the text that Claude writes, as `AgentDirectSession` reports
    /// it: after the observations of the same line went to the service.
    var onPartialTextChange: ((ClaudeStreamSession.PartialText?) -> Void)?
    private var reportedPartialTextRevision = 0

    init(panelID: UUID, sessionID: String, service: RemoteAccessService, codex: Bool = false) {
        self.panelID = panelID
        self.sessionID = sessionID
        self.service = service
        guard codex else {
            model = ClaudeStreamSession(identity: "stand-in", at: Date())
            _ = model.startLines()
            agentWrites(#"{"type":"control_response","response":{"subtype":"success","request_id":"toastty-start-stand-in","response":{"account":{"subscriptionType":"Claude Max"}}}}"#)
            return
        }
        model = CodexAppServerSession(settings: .init(directory: "/work"), identity: "stand-in")
        _ = model.startLines()
        agentWrites(#"{"id":1,"result":{}}"#)
        agentWrites(#"{"id":2,"result":{"account":{"type":"chatgpt","planType":"pro"}}}"#)
        agentWrites(#"{"id":3,"result":{"thread":{"id":"thread-direct","path":"/tmp/rollout-thread-direct.jsonl","cliVersion":"0.172.0"},"model":"gpt-6.2-sol","modelProvider":"openai","approvalPolicy":"on-request","approvalsReviewer":"user"}}"#)
    }

    var acceptsInput: Bool { model.phase == .ready }

    func agentWrites(_ line: String) {
        let outputs = model.receive(line: line, at: Date())
        // As `ClaudeDirectSession`: the service hears of the text before
        // the observations of the same line.
        if model.partialTextRevision != reportedPartialTextRevision {
            service?.noteDirectSessionPartialText(model.partialText, from: self)
        }
        for output in outputs {
            if case .observations(let observations) = output {
                service?.ingestDirectSessionObservations(observations, from: self)
            }
        }
        if model.partialTextRevision != reportedPartialTextRevision {
            reportedPartialTextRevision = model.partialTextRevision
            onPartialTextChange?(model.partialText)
        }
    }

    /// The last line that Toastty wrote for the agent, as an object.
    func lastWritten() throws -> [String: Any] {
        let line = try #require(written.last)
        return try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    /// Claude's ID of the last message that Toastty wrote.
    func lastMessageID() throws -> String {
        let line = try #require(written.last { $0.contains(#""type":"user""#) })
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        return try #require(object["uuid"] as? String)
    }

    func send(text: String, clientRequestID: String, deliveryMode: RemoteMessageDeliveryMode) -> TerminalInputDeliveryResult {
        guard let line = model.messageLine(
            text: text, clientRequestID: clientRequestID, deliveryMode: deliveryMode, messageID: UUID().uuidString.lowercased()
        ) else {
            return .unavailable
        }
        written.append(line)
        return .delivered
    }

    func interrupt() -> TerminalInputDeliveryResult {
        guard let line = model.interruptLine() else { return .unavailable }
        written.append(line)
        return .delivered
    }

    func answer(
        responseID: String,
        answers: [RemoteInteractionAnswer],
        answeredBy: RemoteInteractionAnswerer?
    ) -> RemoteQuestionAnswerResult {
        switch model.answer(responseID: responseID, answers: answers, at: Date()) {
        case .notPending:
            return .rejected(reason: .notPending)
        case .invalid:
            return .rejected(reason: .invalidAnswers)
        case .submitted(let line, let observations):
            written.append(line)
            service?.ingestDirectSessionObservations(observations.map { $0.answered(by: answeredBy) }, from: self)
            return .submitted
        }
    }

    func currentStateObservations() -> [ProviderTranscriptObservation] {
        model.currentStateObservations(at: Date())
    }
}

extension RemoteAccessServiceSafetyTests {
    private static let directSessionInit = #"{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}"#

    private static func directSessionResult(_ subtype: String = "success", answering messageID: String) -> String {
        #"{"type":"result","subtype":"\#(subtype)","is_error":\#(subtype != "success"),"stop_reason":"end_turn","user_message_uuids":["\#(messageID)"]}"#
    }

    private static func directSessionPermissionRequest(_ requestID: String, callID: String) -> String {
        #"{"type":"control_request","request_id":"\#(requestID)","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"\#(callID)","input":{"command":"git push"}}}"#
    }

    @MainActor
    @Test func aDirectSessionGetsTheMessageAsDataAndItsReceiptConfirmsIt() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
        // No start report through the hooks confirmed this launch, so
        // nothing has opened the prompt yet.
        #expect(fixture.summary.inputAvailability.allowsRemoteSend == false)

        let session = DirectSessionStandIn(panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service)
        fixture.service.attachDirectSession(session)
        // The session says that its agent takes a message.
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected the direct session to open the prompt, got \(fixture.summary.inputAvailability)")
            return
        }
        // A key in the panel's terminal does not reach the agent: no draft.
        #expect(fixture.service.noteLocalInput(panelID: fixture.panelID) == false)
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: epoch))
        // The shell's prompt in that terminal is not the agent's end.
        #expect(fixture.sessionRuntimeStore.stopSessionForPanelIfOlderThan(
            panelID: fixture.panelID, minimumRuntime: 0, reason: .idleAtPrompt, at: .now
        ) == false)

        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID,
            clientRequestID: "phone-1",
            expectedInputEpoch: epoch,
            text: "Check the build"
        )
        #expect(fixture.service.performRemoteSend(request, device: device) == .accepted(epoch: epoch))
        #expect(typed.isEmpty)
        #expect(session.written.count == 1)
        // The same request a second time is not written a second time.
        #expect(fixture.service.performRemoteSend(request, device: device) == .duplicate)
        #expect(session.written.count == 1)

        let messageID = try session.lastMessageID()
        session.agentWrites(Self.directSessionInit)
        #expect(fixture.summary.state == .working)
        session.agentWrites(#"{"type":"user","uuid":"\#(messageID)","isReplay":true,"message":{"role":"user","content":"Check the build"}}"#)
        session.agentWrites(#"{"type":"assistant","uuid":"a1","message":{"id":"api-1","model":"claude-haiku","stop_reason":null,"content":[{"type":"text","text":"It is green."}]}}"#)
        session.agentWrites(Self.directSessionResult(answering: messageID))
        try await Self.waitForReceipt("phone-1", mode: nil, in: fixture)
        #expect(Self.userMessageTexts(in: fixture) == ["Check the build"])
        // The turn's end opens the next prompt at once, under a new epoch.
        guard case .openPrompt(let nextEpoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected an open prompt after the turn, got \(fixture.summary.inputAvailability)")
            return
        }
        #expect(nextEpoch != epoch)
    }

    /// The same path with Codex's app-server as the agent: the message is a
    /// request with the send's ID, Codex's user item with that ID is the
    /// receipt, and Codex's own report ends the turn. A request for an
    /// approval takes its answer from the phone as Codex's decision.
    @MainActor
    @Test func aCodexDirectSessionGetsTheMessageAsDataAndItsRequestTakesThePhonesAnswer() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .codex, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service, codex: true
        )
        fixture.service.attachDirectSession(session)
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected the direct session to open the prompt, got \(fixture.summary.inputAvailability)")
            return
        }

        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let request = RemoteMessageSendRequest(
            conversationID: fixture.conversationID,
            clientRequestID: "phone-1",
            expectedInputEpoch: epoch,
            text: "Push the branch"
        )
        #expect(fixture.service.performRemoteSend(request, device: device) == .accepted(epoch: epoch))
        #expect(typed.isEmpty)
        let turnStart = try session.lastWritten()
        #expect(turnStart["method"] as? String == "turn/start")
        #expect((turnStart["params"] as? [String: Any])?["clientUserMessageId"] as? String == "phone-1")
        let turnStartID = try #require(turnStart["id"] as? Int)

        session.agentWrites(#"{"id":\#(turnStartID),"result":{"turn":{"id":"turn-1","status":"inProgress"}}}"#)
        session.agentWrites(#"{"method":"turn/started","params":{"threadId":"thread-direct","turn":{"id":"turn-1","status":"inProgress"}}}"#)
        #expect(fixture.summary.state == .working)
        session.agentWrites(#"{"method":"item/completed","params":{"threadId":"thread-direct","turnId":"turn-1","item":{"type":"userMessage","id":"item-u1","clientId":"phone-1","content":[{"type":"text","text":"Push the branch"}]}}}"#)
        try await Self.waitForReceipt("phone-1", mode: nil, in: fixture)
        #expect(Self.userMessageTexts(in: fixture) == ["Push the branch"])

        session.agentWrites(#"{"method":"item/commandExecution/requestApproval","id":0,"params":{"threadId":"thread-direct","turnId":"turn-1","itemId":"exec-1","command":"git push","cwd":"/work","availableDecisions":["accept","cancel"]}}"#)
        let snapshot = try #require(fixture.service.facadeConversationSnapshot(for: fixture.conversationID, at: .now))
        let interaction = try #require(snapshot.pendingInteractions.first)
        #expect(interaction.kind == .permission)
        #expect(interaction.permission?.preview == "git push\n\nin /work")
        let answer = RemoteQuestionAnswerRequest(
            conversationID: fixture.conversationID,
            interactionID: interaction.id,
            responseID: try #require(interaction.responseID),
            expectedInputEpoch: interaction.inputEpoch,
            clientRequestID: "phone-answer",
            answers: [.init(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["allow"])]
        )
        #expect(fixture.service.performQuestionAnswer(answer, device: device) == .submitted)
        let decision = try session.lastWritten()
        #expect(decision["id"] as? Int == 0)
        #expect((decision["result"] as? [String: Any])?["decision"] as? String == "accept")
        // The request took its one answer.
        #expect(fixture.service.performQuestionAnswer(answer, device: device) != .submitted)
        #expect(fixture.summary.state == .working)

        session.agentWrites(#"{"method":"item/completed","params":{"threadId":"thread-direct","turnId":"turn-1","item":{"type":"agentMessage","id":"msg_1","text":"Pushed.","phase":"final_answer"}}}"#)
        session.agentWrites(#"{"method":"turn/completed","params":{"threadId":"thread-direct","turn":{"id":"turn-1","status":"completed","error":null}}}"#)
        // The turn's end opens the next prompt at once, under a new epoch.
        guard case .openPrompt(let nextEpoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected an open prompt after the turn, got \(fixture.summary.inputAvailability)")
            return
        }
        #expect(nextEpoch != epoch)
    }

    /// The text that Claude writes goes to the iPhone app as live text,
    /// and into no event. The phone hears which row takes the text's place
    /// before it gets that row.
    @MainActor
    @Test func aDirectSessionsLiveTextGoesToThePhoneAndNamesItsRowBeforeTheRow() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .working, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
        let session = DirectSessionStandIn(panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service)
        fixture.service.attachDirectSession(session)
        func delta(_ text: String) -> String {
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}},"session_id":"native-direct","parent_tool_use_id":null,"uuid":"e-1"}"#
        }
        session.agentWrites(Self.directSessionInit)

        // No phone is connected: nothing is made.
        session.agentWrites(delta("The sky"))
        #expect(fixture.server.liveTexts.isEmpty)

        // A phone that connects during the text gets the text so far.
        fixture.server.reportWebSocketCounts(total: 1, native: 1)
        let first = try #require(fixture.server.liveTexts.last)
        #expect(first.conversationID == fixture.conversationID)
        #expect(first.text?.text == "The sky")
        #expect(first.text?.rowEventIDs == [])
        let textID = try #require(first.text?.id)

        // More of the text within the pace's interval waits, and goes out
        // after it.
        fixture.server.removeAllBroadcasts()
        session.agentWrites(delta(" is"))
        #expect(fixture.server.liveTexts.isEmpty)
        try await Task.sleep(for: RemoteLiveTextBroadcaster.sendInterval(textBytes: 0) + .milliseconds(150))
        #expect(fixture.server.liveTexts.map(\.text?.text) == ["The sky is"])

        // Claude Code writes the message. The frame that names the row
        // goes out at once, before the frame with the row.
        fixture.server.removeAllBroadcasts()
        session.agentWrites(delta(" blue."))
        session.agentWrites(#"{"type":"assistant","uuid":"a1","session_id":"native-direct","parent_tool_use_id":null,"message":{"id":"api-1","stop_reason":null,"content":[{"type":"text","text":"The sky is blue."}]}}"#)
        session.agentWrites(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn"}"#)
        let named = try #require(fixture.server.broadcasts.firstIndex { broadcast in
            guard case .conversationLiveText(let liveText) = broadcast else { return false }
            return liveText.text?.isInConversation == true
        })
        guard case .conversationLiveText(let last) = fixture.server.broadcasts[named] else { return }
        #expect(last.text?.id == textID)
        #expect(last.text?.text == "The sky is blue.")
        let rowEventIDs = Set(try #require(last.text?.rowEventIDs))
        let row = try #require(fixture.server.broadcasts.firstIndex { broadcast in
            guard case .conversationEvents(let page) = broadcast else { return false }
            return page.events.contains { rowEventIDs.contains($0.eventID) }
        })
        #expect(named < row)
        // The text is in the conversation once: as the finished message.
        let texts = fixture.server.broadcasts.flatMap { broadcast -> [String] in
            guard case .conversationEvents(let page) = broadcast else { return [] }
            return page.events.compactMap { event in
                if case .assistantMessage(let payload) = event.payload { return payload.text }
                return nil
            }
        }
        #expect(texts == ["The sky is blue."])

        // A text that ends with no message, as when the process ends: the
        // phone hears that the conversation has no live text.
        fixture.server.removeAllBroadcasts()
        session.agentWrites(Self.directSessionInit)
        session.agentWrites(delta("Half a sen"))
        #expect(fixture.server.liveTexts.last?.text?.text == "Half a sen")
        #expect(fixture.server.liveTexts.last?.text?.id != textID)
        fixture.service.noteDirectSessionPartialText(nil, from: session)
        #expect(fixture.server.liveTexts.last == RemoteConversationLiveText(conversationID: fixture.conversationID, text: nil))

        // A phone that connects now gets no text: the conversation has
        // none, and the finished one is in its events.
        fixture.server.removeAllBroadcasts()
        fixture.server.reportWebSocketCounts(total: 2, native: 2)
        #expect(fixture.server.liveTexts.isEmpty)

        // Remote Access is turned off during a text. Nothing follows the
        // conversation any more, so no report can end that text: a phone
        // that connects later must not get it.
        session.agentWrites(delta(" and more"))
        #expect(fixture.server.liveTexts.last?.text?.text == "Half a sen and more")
        fixture.service.setEnabled(false, persist: false)
        fixture.server.reportWebSocketCounts(total: 0, native: 0)
        fixture.server.removeAllBroadcasts()
        fixture.server.reportWebSocketCounts(total: 1, native: 1)
        #expect(fixture.server.liveTexts.isEmpty)
    }

    @MainActor
    @Test func aDirectSessionsRequestTakesTheFirstAnswerFromThePhoneOrTheMac() throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, statusKind: .working, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
        let session = DirectSessionStandIn(panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service)
        fixture.service.attachDirectSession(session)
        // The hook of a direct session's process must not hold the request
        // back to wait for an answer of its own.
        #expect(fixture.sessionRuntimeStore.handleClaudeQuestion(
            .init(phase: .begin, sessionID: fixture.sessionID, panelID: fixture.panelID, responseID: "hook-response"),
            at: .now
        ).status == .unavailable)

        session.agentWrites(Self.directSessionInit)
        session.agentWrites(Self.directSessionPermissionRequest("req-1", callID: "toolu_1"))
        let snapshot = try #require(fixture.service.facadeConversationSnapshot(for: fixture.conversationID, at: .now))
        let interaction = try #require(snapshot.pendingInteractions.first)
        #expect(interaction.kind == .permission)
        #expect(interaction.permission?.preview == "git push")
        func answer(_ option: String, to interaction: RemotePendingInteraction, id: String) throws -> RemoteQuestionAnswerRequest {
            RemoteQuestionAnswerRequest(
                conversationID: fixture.conversationID,
                interactionID: interaction.id,
                responseID: try #require(interaction.responseID),
                expectedInputEpoch: interaction.inputEpoch,
                clientRequestID: id,
                answers: [.init(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: [option])]
            )
        }

        // A phone that may not approve requests cannot answer. A newly
        // paired phone may, until the user turns that off.
        let deviceID = try #require(fixture.service.devices.first { $0.authKind == .native }?.id)
        fixture.service.setDevicePermissionApproval(false, for: deviceID)
        var device = try #require(fixture.service.devices.first { $0.id == deviceID })
        let refused = fixture.service.performQuestionAnswer(try answer("allow", to: interaction, id: "phone"), device: device)
        #expect(refused == .rejected(reason: .approvalsDisabled))
        #expect(session.written.contains { $0.contains(#""type":"control_response""#) } == false)
        fixture.service.setDevicePermissionApproval(true, for: deviceID)
        device = try #require(fixture.service.devices.first { $0.id == deviceID })

        // The phone allows. The Mac's deny comes second and changes nothing.
        let allowed = fixture.service.performQuestionAnswer(try answer("allow", to: interaction, id: "phone"), device: device)
        #expect(allowed == .submitted)
        let mac = fixture.service.subscribeToConversation(inPanel: fixture.panelID)
        defer { mac.cancel() }
        #expect(mac.answerQuestion(try answer("deny", to: interaction, id: "mac")) == .rejected(reason: .notPending))
        let responses = session.written.filter { $0.contains(#""type":"control_response""#) }
        #expect(responses.count == 1)
        #expect(responses.first?.contains(#""behavior":"allow""#) == true)
        let afterAnswer = try #require(fixture.service.facadeConversationSnapshot(for: fixture.conversationID, at: .now))
        #expect(afterAnswer.pendingInteractions.isEmpty)
        // The request's one resolution names the answer that Claude got
        // and the phone that gave it, for every chat that reads it. The
        // Mac's refused answer left no trace.
        func resolutions() throws -> [ConversationInteractionResolvedPayload] {
            guard case .page(let page) = mac.events(before: nil, limit: 200) else {
                Issue.record("Expected the conversation's events")
                return []
            }
            return page.events.compactMap { event in
                guard case .interactionResolved(let payload) = event.payload else { return nil }
                return payload
            }
        }
        #expect(try resolutions() == [ConversationInteractionResolvedPayload(
            interactionID: interaction.id,
            resolution: .resolved,
            answers: [.init(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["allow"])],
            answeredBy: .device(id: deviceID, name: device.name)
        )])

        // The Mac can answer a direct session's permission request: there
        // is no prompt in a terminal that would take the answer.
        session.agentWrites(Self.directSessionPermissionRequest("req-2", callID: "toolu_2"))
        let next = try #require(fixture.service.facadeConversationSnapshot(for: fixture.conversationID, at: .now)?
            .pendingInteractions.first)
        #expect(mac.answerQuestion(try answer("deny", to: next, id: "mac-2")) == .submitted)
        #expect(session.written.last?.contains(#""behavior":"deny""#) == true)
        #expect(try resolutions().last == ConversationInteractionResolvedPayload(
            interactionID: next.id,
            resolution: .resolved,
            answers: [.init(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["deny"])],
            answeredBy: .mac
        ))
        #expect(try resolutions().count == 2)
    }

    @MainActor
    @Test func aConversationThatLeavesItsDirectSessionIsATerminalConversationAgain() throws {
        // Continue in Terminal ends the direct session, and the same
        // conversation goes on in the panel's terminal.
        let fixture = try RemoteBootstrapFixture(agent: .claude, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
        let session = DirectSessionStandIn(panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service)
        fixture.service.attachDirectSession(session)
        #expect(fixture.service.hostReadsTurnState(inPanel: fixture.panelID))
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected the direct session to open the prompt, got \(fixture.summary.inputAvailability)")
            return
        }

        fixture.service.detachDirectSession(session)

        // A turn end of the terminal's agent is a report that can come
        // early: the prompt opens after its time to settle, not at once.
        #expect(fixture.service.hostReadsTurnState(inPanel: fixture.panelID) == false)

        // Until the terminal's agent starts, the panel's session is still
        // the direct one, and its terminal is a plain shell. A phone's
        // message is not typed into that shell, and not given to the
        // process that ended.
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let sent = fixture.service.performRemoteSend(RemoteMessageSendRequest(
            conversationID: fixture.conversationID,
            clientRequestID: "phone-during-the-handoff",
            expectedInputEpoch: epoch,
            text: "Check the build"
        ), device: device)
        #expect(sent != .accepted(epoch: epoch))
        #expect(typed.isEmpty)
        #expect(session.written.isEmpty)
    }

    @MainActor
    @Test func aDirectSessionKeepsNoFeedOfItsHooks() throws {
        // The hooks of a direct session's process report as a terminal
        // agent's do. A feed kept from them would stay as the
        // conversation's after the session, and the start report of the
        // Claude Code that goes on in the terminal would count as a rewrite.
        func startsAFeed(direct: Bool) throws -> Bool {
            let fixture = try RemoteBootstrapFixture(agent: .claude)
            defer { fixture.removeRuntimeFiles() }
            if direct { fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID) }
            #expect(fixture.confirmCurrentLaunchBinding())
            let started = fixture.sessionRuntimeStore.resetProviderConversationFeed(
                managedSessionID: fixture.sessionID,
                provider: .claude,
                nativeSessionID: fixture.resumeRecord.nativeSessionID,
                snapshotID: "claude:\(fixture.resumeRecord.nativeSessionID)",
                at: Date()
            )
            #expect(started == (fixture.sessionRuntimeStore.providerConversationFeed(
                managedSessionID: fixture.sessionID) != nil))
            return started
        }
        #expect(try startsAFeed(direct: false))
        #expect(try startsAFeed(direct: true) == false)
    }

    @MainActor
    @Test func aMessageIsNotTypedForAnAgentThatTheConversationDoesNotFollowYet() throws {
        // Continue in Terminal: the direct session ends at its open prompt,
        // and Claude Code starts in the panel's terminal. The conversation
        // follows the new session a moment after it starts. Until then its
        // prompt state is the old session's.
        let fixture = try RemoteBootstrapFixture(agent: .claude, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        var typed: [String] = []
        fixture.terminalRuntimeRegistry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        fixture.terminalRuntimeRegistry.setAutomationSendTextHandlerForTesting { text, _, _, _ in
            typed.append(text)
            return true
        }
        fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
        let session = DirectSessionStandIn(panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service)
        fixture.service.attachDirectSession(session)
        fixture.service.detachDirectSession(session)
        // The conversation still has the ended session's open prompt.
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected the old session's open prompt, got \(fixture.summary.inputAvailability)")
            return
        }

        let selection = try #require(fixture.store.state.selectedWorkspaceSelection())
        fixture.sessionRuntimeStore.startSession(
            sessionID: "terminal-\(UUID().uuidString)",
            agent: .claude,
            panelID: fixture.panelID,
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: Date()
        )
        let device = try #require(fixture.service.devices.first { $0.authKind == .native })
        let sent = fixture.service.performRemoteSend(RemoteMessageSendRequest(
            conversationID: fixture.conversationID,
            clientRequestID: "phone-before-the-terminal-agent-is-up",
            expectedInputEpoch: epoch,
            text: "Check the build"
        ), device: device)
        #expect(sent == .rejected(reason: .notBound))
        #expect(typed.isEmpty)
    }

    @MainActor
    @Test func aDirectSessionsTranscriptFileGivesTheHistoryOnly() async throws {
        let fixture = try RemoteBootstrapFixture(agent: .claude, pairNativeDevice: true)
        defer { fixture.removeRuntimeFiles() }
        fixture.sessionRuntimeStore.markDirectSession(sessionID: fixture.sessionID)
        let session = DirectSessionStandIn(panelID: fixture.panelID, sessionID: fixture.sessionID, service: fixture.service)
        fixture.service.attachDirectSession(session)
        guard case .openPrompt(let epoch) = fixture.summary.inputAvailability else {
            Issue.record("Expected the direct session to open the prompt")
            return
        }

        // A message from before the session began to report: an earlier
        // process of this conversation wrote it. It is shown, and it does
        // not close the prompt as a new message of a terminal's agent does.
        let transcript = try FileHandle(forWritingTo: URL(filePath: fixture.resumeRecord.sessionFilePath))
        defer { try? transcript.close() }
        try transcript.seekToEnd()
        try transcript.write(contentsOf: Self.claudeUserLine("Earlier", id: "old-1", at: Date().addingTimeInterval(-600)))
        await SessionRuntimeStoreTestSupport.waitUntil { Self.userMessageTexts(in: fixture) == ["Earlier"] }
        #expect(Self.userMessageTexts(in: fixture) == ["Earlier"])
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: epoch))

        // A record from after that moment is the session's to give, with
        // its receipt. The file's copy is not a second message.
        try transcript.write(contentsOf: Self.claudeUserLine("Later", id: "new-1", at: Date().addingTimeInterval(60)))
        try transcript.write(contentsOf: Self.claudeUserLine("Earlier still", id: "old-0", at: Date().addingTimeInterval(-900)))
        await SessionRuntimeStoreTestSupport.waitUntil { Self.userMessageTexts(in: fixture).contains("Earlier still") }
        #expect(Self.userMessageTexts(in: fixture) == ["Earlier", "Earlier still"])
        #expect(fixture.summary.inputAvailability == .openPrompt(epoch: epoch))
    }
}
