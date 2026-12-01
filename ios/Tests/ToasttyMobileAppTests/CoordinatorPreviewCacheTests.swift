import Foundation
import RemoteProtocol
import Security
import Synchronization
@testable import ToasttyMobileApp
import ToasttyMobileDomain
import XCTest

@MainActor
final class CoordinatorPreviewCacheTests: XCTestCase {
    func testRelaunchRestoresOnlyOrdinaryTextWithMatchingRowIdentities() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = fixture.cache()
        await cache.setEnabled(true)
        cache.restore(credential: fixture.credential)

        let events: [CompatibleConversationEvent] = [
            fixture.event(1, .userMessage(.init(
                text: "See [the task](toastty://task/\(UUID())).\n[Attachment: private-photo.jpg]",
                clientRequestID: "private-request-id",
                attachmentPaths: ["/private/real-photo.jpg"]
            ))),
            fixture.event(2, .assistantMessage(.init(text: "I am typing", phase: .commentary))),
            fixture.event(3, .assistantMessage(.init(text: "An unclassified reply"))),
            fixture.event(4, .assistantMessage(.init(text: "**Done.** See [results](https://private.example/result).", phase: .final))),
            fixture.event(5, .userMessage(.init(text: "[Toastty] Wake: digest details\n- private task"))),
            fixture.event(6, .assistantMessage(.init(text: "Private wake reply", phase: .final))),
            fixture.event(7, .userMessage(.init(text: CoordinatorMessageHeader.message(from: .coordinator, text: "Private sender")))),
            fixture.event(8, .assistantMessage(.init(text: "Private sender reply", phase: .final))),
            fixture.event(9, .userMessage(.init(text: "Check this.\n[Attachment: older-photo.jpg]"))),
            fixture.event(10, .assistantMessage(.init(text: "~~~toastty-cards\nprivate-card-json", phase: .final))),
            fixture.event(11, .toolFinished(.init(callID: "private-tool", detail: "private-tool-arguments"))),
            .unknown(conversationID: fixture.conversation, sequence: 12, kind: "private-unknown"),
        ]

        fixture.save(events, to: cache)
        await cache.flushPendingSave()
        XCTAssertNil(cache.page)

        let restored = await fixture.restorePage()
        let page = try XCTUnwrap(restored)
        XCTAssertEqual(page.rows.map(\.text), ["See the task.", "Done. See results.", "Check this."])
        XCTAssertEqual(page.rows.map(\.role), [.user, .assistant, .user])
        XCTAssertEqual(page.rows.map(\.id.sequence), [1, 4, 9])
        XCTAssertEqual(page.rows[0].id.conversationID, fixture.conversation.rawValue)
        XCTAssertEqual(page.rows[0].id.projectionRunID, fixture.run.rawValue)
        XCTAssertEqual(page.rows[0].id.projectionGeneration, 4)
        XCTAssertEqual(page.confirmedAt.timeIntervalSince(fixture.confirmedAt), 0, accuracy: 0.001)

        let file = try fixture.onlySavedFile()
        let bytes = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(bytes.contains("private"))
        XCTAssertFalse(bytes.contains("older-photo"))
        XCTAssertFalse(bytes.contains(fixture.credential.bearerToken))
        XCTAssertTrue(file.lastPathComponent.allSatisfy { $0.isHexDigit })
    }

    func testBoundsRowsAndEncodedBytesAndMissesOversizedNewestMessage() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = fixture.cache()
        await cache.setEnabled(true)
        cache.restore(credential: fixture.credential)

        fixture.save((1...45).map { fixture.userEvent($0, text: "Message \($0)") }, to: cache)
        await cache.flushPendingSave()
        let bounded = await fixture.restorePage()
        XCTAssertEqual(bounded?.rows.map(\.id.sequence), Array(UInt64(6)...UInt64(45)))

        let largeBody = String(repeating: "\"", count: 6_000)
        fixture.save((1...45).map { fixture.userEvent($0, text: largeBody) }, to: cache)
        await cache.flushPendingSave()
        let bytes = try Data(contentsOf: fixture.onlySavedFile())
        XCTAssertLessThanOrEqual(bytes.count, 128 * 1024)
        let fittedPage = await fixture.restorePage()
        let fitted = try XCTUnwrap(fittedPage)
        XCTAssertLessThan(fitted.rows.count, 40)
        XCTAssertEqual(fitted.rows.last?.id.sequence, 45)
        XCTAssertEqual(fitted.rows.map(\.id.sequence), Array(UInt64(46 - fitted.rows.count)...45))

        fixture.save([
            fixture.userEvent(1, text: "Older selected text"),
            fixture.userEvent(2, text: String(repeating: "a", count: 128 * 1024 + 1)),
        ], to: cache)
        await cache.flushPendingSave()
        let oversized = await fixture.restorePage()
        XCTAssertNil(oversized)
    }

    func testRequiresOptInReadScopeAndTheInstalledPairingTuple() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = fixture.cache()
        XCTAssertFalse(cache.enabled)
        XCTAssertTrue(cache.install(credential: fixture.credential))
        fixture.save([fixture.userEvent(1, text: "Hello")], to: cache)
        await cache.flushPendingSave()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.path))
        await cache.setEnabled(true)
        fixture.save([fixture.userEvent(1, text: "Hello")], to: cache)
        await cache.flushPendingSave()

        let current = try fixture.restoredCredential()
        let persistedPage = await fixture.restorePage(credential: current)
        XCTAssertEqual(persistedPage?.rows.first?.text, "Hello")

        let variants = [
            try StoredMobileCredential(
                gatewayURL: URL(string: "https://replacement.preview-tests.ts.net")!, device: current.device,
                credentialCreatedAt: current.credentialCreatedAt, bearerToken: current.bearerToken
            ),
            try StoredMobileCredential(
                gatewayURL: current.gatewayURL, device: .init(id: UUID(), name: current.device.name, scopes: [.read]),
                credentialCreatedAt: current.credentialCreatedAt, bearerToken: current.bearerToken
            ),
            try StoredMobileCredential(
                gatewayURL: current.gatewayURL, device: current.device,
                credentialCreatedAt: current.credentialCreatedAt.addingTimeInterval(1), bearerToken: current.bearerToken
            ),
            try StoredMobileCredential(
                gatewayURL: current.gatewayURL,
                device: .init(id: current.device.id, name: current.device.name, scopes: [.send]),
                credentialCreatedAt: current.credentialCreatedAt, bearerToken: current.bearerToken
            ),
        ]
        for wrong in variants {
            let page = await fixture.restorePage(credential: wrong)
            XCTAssertNil(page)
        }
        // Device display settings are not part of the installed pairing scope.
        let renamed = try StoredMobileCredential(
            gatewayURL: current.gatewayURL,
            device: .init(id: current.device.id, name: "Another name", scopes: [.read]),
            credentialCreatedAt: current.credentialCreatedAt, bearerToken: current.bearerToken
        )
        let updatedName = await fixture.restorePage(credential: renamed)
        XCTAssertEqual(updatedName?.rows.first?.text, "Hello")
        await cache.setEnabled(false)
        let disabled = await fixture.restorePage()
        XCTAssertNil(disabled)
    }

    func testCurrentDeviceRefreshKeepsTheInstalledPairingAndWithdrawsChangedOrDeniedAccess() async throws {
        for losesRead in [false, true] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let installed = try fixture.restoredCredential()
            let cache = fixture.cache()
            await cache.setEnabled(true)
            XCTAssertTrue(cache.install(credential: fixture.credential))
            fixture.save([fixture.userEvent(1, text: "Confirmed message")], to: cache)
            await cache.flushPendingSave()

            let reopened = fixture.cache()
            reopened.restore(credential: installed)
            await reopened.flushPendingRestore()
            var response = RemoteGatewayCurrentDeviceResponse(
                device: installed.device, credentialCreatedAt: fixture.credential.credentialCreatedAt
            )
            reopened.confirmCurrentDevice(response, gatewayURL: installed.gatewayURL)
            XCTAssertEqual(reopened.page?.rows.first?.text, "Confirmed message")

            if losesRead {
                response.device.scopes = [.send]
            } else {
                response.credentialCreatedAt.addTimeInterval(1)
            }
            reopened.confirmCurrentDevice(response, gatewayURL: installed.gatewayURL)
            XCTAssertNil(reopened.page)
            let nextLaunch = await fixture.restorePage(credential: installed)
            XCTAssertNil(nextLaunch)
        }
    }

    func testAppliesCompleteProtectionToInitialAndReplacementFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = await fixture.seed()
        let file = try fixture.onlySavedFile()
        let first = try FileManager.default.attributesOfItem(atPath: file.path)

        fixture.save([fixture.userEvent(2, text: "A replacement from the Mac")], to: cache)
        await cache.flushPendingSave()
        XCTAssertEqual(try fixture.onlySavedFile(), file)
        let next = try FileManager.default.attributesOfItem(atPath: file.path)
        let firstInode = try XCTUnwrap(first[.systemFileNumber] as? NSNumber)
        let nextInode = try XCTUnwrap(next[.systemFileNumber] as? NSNumber)
        XCTAssertNotEqual(firstInode, nextInode)
        let restored = await fixture.restorePage()
        XCTAssertEqual(restored?.rows.first?.text, "A replacement from the Mac")

        let protections = [first[.protectionKey], next[.protectionKey]]
#if targetEnvironment(simulator)
        if protections.allSatisfy({ $0 == nil }) {
            throw XCTSkip("Simulator reported no FileAttributeKey.protectionKey after either protected write")
        }
#endif
        for value in protections {
            let protection = (value as? FileProtectionType)?.rawValue ?? (value as? String)
            XCTAssertEqual(protection, FileProtectionType.complete.rawValue)
        }
    }

    func testRejectsExpiredFutureCorruptAndOversizedFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = await fixture.seed()
        let file = try fixture.onlySavedFile()
        let original = try Data(contentsOf: file)
        for time in [fixture.confirmedAt.addingTimeInterval(-86_400), fixture.confirmedAt.addingTimeInterval(3_600)] {
            var record = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            record["confirmedAt"] = time.timeIntervalSinceReferenceDate
            try JSONSerialization.data(withJSONObject: record).write(to: file, options: [.atomic, .completeFileProtection])
            let page = await fixture.restorePage()
            XCTAssertNil(page)
            if time < fixture.confirmedAt { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
        }
        var versionMismatch = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        versionMismatch["version"] = 2
        let invalidContents = [
            Data(repeating: 0x61, count: 128 * 1024 + 1),
            Data("invalid JSON".utf8),
            try JSONSerialization.data(withJSONObject: versionMismatch),
        ]
        for invalid in invalidContents {
            try invalid.write(to: file, options: [.atomic, .completeFileProtection])
            let page = await fixture.restorePage()
            XCTAssertNil(page)
        }
        // A temporary miss does not change the confirmation time of a later read.
        try original.write(to: file, options: [.atomic, .completeFileProtection])
        let restored = await fixture.restorePage()
        XCTAssertEqual(restored?.rows.first?.text, "Saved Coordinator message")
        await cache.invalidatePairing()
    }

    func testKeychainRevocationSurvivesFileRemovalFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = await fixture.seed(failRemoval: true)
        let file = try fixture.onlySavedFile()
        let previousPreferences = fixture.preferences

        let invalidated = await cache.invalidatePairing()
        XCTAssertTrue(invalidated)
        XCTAssertFalse(fixture.security.hasToken)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        fixture.setPreferences(previousPreferences)
        let relaunched = await fixture.restorePage()
        XCTAssertNil(relaunched)
    }

    func testFileRemovalSurvivesKeychainRevocationFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = await fixture.seed()
        let file = try fixture.onlySavedFile()
        let previousPreferences = fixture.preferences
        fixture.security.failDeletion()

        let invalidated = await cache.invalidatePairing()
        XCTAssertTrue(invalidated)
        XCTAssertTrue(fixture.security.hasToken)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        fixture.setPreferences(previousPreferences)
        let relaunched = await fixture.restorePage()
        XCTAssertNil(relaunched)
    }

    func testSamePairingStartsEmptyAndCanSaveAfterBothCleanupPathsFail() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = await fixture.seed(failRemoval: true)
        let file = try fixture.onlySavedFile()
        fixture.security.failDeletion()

        XCTAssertTrue(cache.beginInvalidatingPairing())
        let relaunched = await fixture.restorePage()
        XCTAssertNil(relaunched)
        let installed = cache.install(credential: fixture.credential)
        XCTAssertTrue(installed)
        XCTAssertTrue(fixture.security.hasToken)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let replacement = await fixture.restorePage()
        XCTAssertNil(replacement)

        fixture.save([fixture.userEvent(1, text: "A fresh Mac read")], to: cache)
        await cache.flushPendingSave()
        let fresh = await fixture.restorePage(credential: try fixture.restoredCredential())
        XCTAssertEqual(fresh?.rows.first?.text, "A fresh Mac read")
    }

    func testManualUnpairWithdrawsTheSavedPageBeforeBestEffortRevoke() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let cache = await fixture.seed(failRemoval: true)
        let file = try fixture.onlySavedFile()
        let original = await fixture.restorePage()
        XCTAssertEqual(original?.rows.first?.text, "Saved Coordinator message")
        fixture.security.failDeletion()

        let credential = fixture.credential
        let vault = TestAppCredentialVault(initialCredential: credential)
        let controller = AppSessionController(
            runtimeMode: .fixture,
            usesFixtureHarness: true,
            credentialVault: vault,
            pairingClient: TestAppPairingClient(),
            scanner: TestAppPairingScanner(),
            deviceName: { "Test iPhone" },
            initialState: .paired(.live),
            initialPairedDevice: PairedDevicePresentation(credential: credential),
            initialSnapshot: ToasttyMobileFixture.home,
            initialConnectionState: .live,
            coordinatorPreview: cache
        )
        await controller.restoreIfNeeded()

        let revoked = expectation(description: "Best-effort remote revoke")
        let unpaired = await controller.unpair {
            let currentCredential = await vault.currentCredential()
            XCTAssertEqual(currentCredential, credential)
            let interruptedRelaunch = await fixture.restorePage()
            XCTAssertNil(interruptedRelaunch)
            revoked.fulfill()
        }
        let revokeResult = await XCTWaiter.fulfillment(of: [revoked], timeout: 1)
        XCTAssertEqual(revokeResult, .completed)
        XCTAssertTrue(unpaired)
        XCTAssertEqual(controller.state, .unpaired)
        let removedCredential = await vault.currentCredential()
        XCTAssertNil(removedCredential)
        XCTAssertTrue(fixture.security.hasToken)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let afterUnpair = await fixture.restorePage()
        XCTAssertNil(afterUnpair)
    }

    func testWithdrawalAndLateSaveRespectTheCurrentVisit() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        _ = await fixture.seed()
        let cache = fixture.cache()
        cache.restore(credential: fixture.credential)
        await cache.flushPendingRestore()
        XCTAssertNotNil(cache.page)
        cache.hidePageForProtection()
        XCTAssertNil(cache.page)
        cache.retryRestore()
        await cache.flushPendingRestore()
        XCTAssertNotNil(cache.page)

        fixture.save([fixture.userEvent(1, text: "Abandoned visit")], to: cache)
        cache.beginLeavingRoot()
        XCTAssertNil(cache.page)
        let afterLeaving = await fixture.restorePage()
        XCTAssertNil(afterLeaving)

        let laterVisit = fixture.cache()
        laterVisit.cancelRestore()
        laterVisit.restore(credential: fixture.credential)
        await laterVisit.flushPendingRestore()
        XCTAssertNil(laterVisit.page)
        fixture.save([fixture.userEvent(1, text: "A later visit")], to: laterVisit)
        await laterVisit.flushPendingSave()
        let current = await fixture.restorePage()
        XCTAssertEqual(current?.rows.first?.text, "A later visit")
    }
}

@MainActor
private struct Fixture {
    let suite = "CoordinatorPreviewCacheTests.\(UUID().uuidString)"
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let security = PreviewTestKeychain()
    let conversation = RemoteConversationID()
    let run = RemoteProjectionRunID()
    let confirmedAt = Date()
    let credential: StoredMobileCredential

    init() throws {
        credential = try StoredMobileCredential(
            gatewayURL: XCTUnwrap(URL(string: "https://studio.preview-tests.ts.net")),
            device: .init(id: UUID(), name: "iPhone", scopes: [.read, .send]),
            credentialCreatedAt: Date(timeIntervalSinceReferenceDate: 800_000_000.500_998),
            bearerToken: String(repeating: "A", count: 43)
        )
    }

    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    var preferences: [String: Any] { defaults.persistentDomain(forName: suite) ?? [:] }

    func setPreferences(_ preferences: [String: Any]) {
        defaults.setPersistentDomain(preferences, forName: suite)
    }

    func cache(failRemoval: Bool = false) -> CoordinatorPreviewCache {
        CoordinatorPreviewCache(directory: directory, defaults: defaults, securityClient: security) { url in
            if failRemoval { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }
    }

    func seed(failRemoval: Bool = false) async -> CoordinatorPreviewCache {
        let cache = cache(failRemoval: failRemoval)
        await cache.setEnabled(true)
        cache.restore(credential: credential)
        save([userEvent(1, text: "Saved Coordinator message")], to: cache)
        await cache.flushPendingSave()
        return cache
    }

    func save(_ events: [CompatibleConversationEvent], to cache: CoordinatorPreviewCache) {
        cache.save(
            conversationID: conversation.rawValue, projectionRunID: run,
            projectionGeneration: 4, confirmedAt: confirmedAt, events: events
        )
    }

    func restoredCredential() throws -> StoredMobileCredential {
        let data = try ConversationEventCoding.makeEncoder().encode(credential)
        return try ConversationEventCoding.makeDecoder().decode(StoredMobileCredential.self, from: data)
    }

    func restorePage(credential: StoredMobileCredential? = nil) async -> CoordinatorPreviewPage? {
        let newCache = cache()
        newCache.restore(credential: credential ?? self.credential)
        await newCache.flushPendingRestore()
        return newCache.page
    }

    func userEvent(_ sequence: Int, text: String) -> CompatibleConversationEvent {
        event(sequence, .userMessage(.init(text: text)))
    }

    func event(_ sequence: Int, _ payload: ConversationEventPayload) -> CompatibleConversationEvent {
        .known(ConversationEvent(
            conversationID: conversation, sequence: UInt64(sequence), eventID: "event-\(sequence)",
            timestamp: confirmedAt.addingTimeInterval(-10), provider: .codex, payload: payload
        ))
    }

    func onlySavedFile() throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        return try XCTUnwrap(files.first)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }
}

private final class PreviewTestKeychain: MobileCredentialSecurityClient, Sendable {
    private struct State: Sendable {
        var token: Data?
        var failDeletion = false
    }

    private let state = Mutex(State())

    var hasToken: Bool { state.withLock { $0.token != nil } }

    func failDeletion() { state.withLock { $0.failDeletion = true } }

    func copy(_ locator: KeychainItemLocator) -> KeychainCopyResult {
        state.withLock { $0.token.map(KeychainCopyResult.data) ?? .status(errSecItemNotFound) }
    }

    func add(_ item: KeychainItemToAdd) -> OSStatus {
        state.withLock {
            guard $0.token == nil else { return errSecDuplicateItem }
            $0.token = item.data
            return errSecSuccess
        }
    }

    func update(_ locator: KeychainItemLocator, data: Data) -> OSStatus {
        state.withLock {
            guard $0.token != nil else { return errSecItemNotFound }
            $0.token = data
            return errSecSuccess
        }
    }

    func delete(_ locator: KeychainItemLocator) -> OSStatus {
        state.withLock {
            guard !$0.failDeletion else { return errSecInteractionNotAllowed }
            $0.token = nil
            return errSecSuccess
        }
    }
}
