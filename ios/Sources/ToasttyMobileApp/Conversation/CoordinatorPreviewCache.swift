import Combine
import ConversationUI
import CryptoKit
import Darwin
import Foundation
import Observation
import RemoteProtocol
import Security
import Synchronization
import ToasttyMobileDomain

@MainActor
@Observable
final class CoordinatorPreviewCache {
    // Deliver Mac receipts even while the saved screen covers the live chat.
    let macHistoryUpdates = PassthroughSubject<Void, Never>()
    private(set) var enabled: Bool
    private(set) var page: CoordinatorPreviewPage?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let disk: CoordinatorPreviewDisk
    @ObservationIgnored private var pairingScope: String?
    @ObservationIgnored private var allowsStartupRestore = true
    @ObservationIgnored private var restoreAttempt = UUID()
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(
        directory: URL = URL.cachesDirectory.appending(path: "CoordinatorPreview", directoryHint: .isDirectory),
        defaults: UserDefaults = .standard,
        securityClient: any MobileCredentialSecurityClient = SystemMobileCredentialSecurityClient(),
        tokenAccount: String = "active",
        removeDirectory: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    ) {
        self.defaults = defaults
        self.enabled = defaults.bool(forKey: Self.preferenceKey)
        self.disk = CoordinatorPreviewDisk(
            directory: directory,
            securityClient: securityClient,
            tokenAccount: tokenAccount,
            removeDirectory: removeDirectory
        )
    }

    private static let preferenceKey = "toastty.coordinatorPreview.enabled"
    private static let returnHintKey = "toastty.coordinatorPreview.returnToken"

    private var returnToken: UUID? {
        defaults.string(forKey: Self.returnHintKey).flatMap(UUID.init(uuidString:))
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) async -> Bool {
        self.enabled = enabled
        defaults.set(enabled, forKey: Self.preferenceKey)
        guard !enabled else { return true }
        return await leaveRoot()
    }

    /// The vault restored the current record. The local read can run in
    /// parallel with connecting to the Mac.
    func restore(credential: StoredMobileCredential) {
        let scope = Self.scope(gatewayURL: credential.gatewayURL, device: credential.device, installedDate: credential.credentialCreatedAt)
        if pairingScope != scope {
            expiryTask?.cancel()
            saveTask?.cancel()
            saveTask = nil
            _ = disk.advanceRevision()
        }
        pairingScope = scope
        retryRestore()
    }

    func macHistoryDidUpdate() {
        if page != nil { macHistoryUpdates.send(()) }
    }

    func retryRestore() {
        hidePageForProtection()
        guard allowsStartupRestore, enabled, let scope = pairingScope, let token = returnToken else { return }
        let attempt = restoreAttempt
        restoreTask = Task { [weak self, disk] in
            let preview = await disk.read(scope: scope, token: token)
            guard let self, !Task.isCancelled, restoreAttempt == attempt,
                  returnToken == token, let preview, preview.isFresh(at: Date()) else { return }
            page = preview
            scheduleExpiry(at: preview.expiresAt)
        }
    }

    private func scheduleExpiry(at deadline: Date) {
        expiryTask?.cancel()
        let delay = max(0, deadline.timeIntervalSinceNow)
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.beginLeavingRoot()
        }
    }

    func hidePageForProtection() {
        restoreAttempt = UUID()
        restoreTask?.cancel()
        restoreTask = nil
        page = nil
    }

    func cancelRestore() {
        allowsStartupRestore = false
        hidePageForProtection()
    }

    /// A newly installed pairing starts empty even if the issued tuple repeats.
    @discardableResult
    func install(credential: StoredMobileCredential) -> Bool {
        guard beginInvalidatingPairing() else { return false }
        pairingScope = Self.scopeFromMac(
            gatewayURL: credential.gatewayURL, device: credential.device, issuedAt: credential.credentialCreatedAt
        )
        return true
    }

    func confirmCurrentDevice(_ response: RemoteGatewayCurrentDeviceResponse, gatewayURL: URL) {
        guard let pairingScope else { return }
        if Self.scopeFromMac(gatewayURL: gatewayURL, device: response.device, issuedAt: response.credentialCreatedAt) != pairingScope {
            beginInvalidatingPairing()
        }
    }

    @discardableResult
    func invalidatePairing() async -> Bool {
        pairingScope = nil
        return await leaveRoot()
    }

    @discardableResult
    func beginInvalidatingPairing() -> Bool {
        pairingScope = nil
        fenceCurrentVisit()
        return beginWithdrawingReturnHint()
    }

    @discardableResult
    func leaveRoot() async -> Bool {
        fenceCurrentVisit()
        // Flush the credential-free hint before suspension. A process exit
        // can interrupt cleanup of the other two parts of the grant.
        guard withdrawReturnHint() else { return disk.invalidateNow() }
        await withCheckedContinuation { continuation in
            disk.invalidate { _ in continuation.resume() }
        }
        return true
    }

    @discardableResult
    func beginLeavingRoot() -> Bool {
        fenceCurrentVisit()
        guard enabled || defaults.object(forKey: Self.returnHintKey) != nil else { return true }
        return beginWithdrawingReturnHint()
    }

    private func beginWithdrawingReturnHint() -> Bool {
        if withdrawReturnHint() {
            disk.invalidate()
            return true
        }
        // If the hint cannot be flushed, revoke one of the other two parts
        // before returning to the caller.
        return disk.invalidateNow()
    }

    private func withdrawReturnHint() -> Bool {
        defaults.removeObject(forKey: Self.returnHintKey)
        return defaults.synchronize() && defaults.object(forKey: Self.returnHintKey) == nil
    }

    private func fenceCurrentVisit() {
        cancelRestore()
        expiryTask?.cancel()
        expiryTask = nil
        saveTask?.cancel()
        saveTask = nil
        _ = disk.advanceRevision()
    }

    /// This receives the live page and the time of its successful current Mac
    /// read. The caller limits capture to the visible Coordinator root.
    func save(
        conversationID: UUID,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        confirmedAt: Date,
        events: [CompatibleConversationEvent]
    ) {
        guard enabled, let scope = pairingScope else { return }
        if events.isEmpty {
            beginLeavingRoot()
            return
        }
        saveTask?.cancel()
        let revision = disk.advanceRevision()
        let token = returnToken
        saveTask = Task { [weak self, disk] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let outcome = await disk.save(
                scope: scope,
                revision: revision,
                existingToken: token,
                conversationID: conversationID,
                projectionRunID: projectionRunID,
                projectionGeneration: projectionGeneration,
                confirmedAt: confirmedAt,
                events: events
            )
            guard let self, !Task.isCancelled, disk.isCurrentRevision(revision) else { return }
            switch outcome {
            case .saved(let token):
                defaults.set(token.uuidString, forKey: Self.returnHintKey)
                if defaults.synchronize() && returnToken == token {
                    scheduleExpiry(at: confirmedAt.addingTimeInterval(CoordinatorPreviewPage.lifetime))
                } else {
                    beginLeavingRoot()
                }
            case .noPage:
                beginLeavingRoot()
            case .failed:
                break
            }
        }
    }

    /// Lets a fixture finish a simulated visit before restarting its session.
    func flushPendingSave() async {
        await saveTask?.value
    }

    func flushPendingRestore() async {
        await restoreTask?.value
    }

    private struct PairingTuple: Encodable {
        let gatewayURL: String
        let deviceID: UUID
        let credentialCreatedAt: Date
    }

    // Both pairing and current-device responses use the Mac's issue time.
    // Compare that time as it will be decoded from the existing vault record.
    private static func scopeFromMac(gatewayURL: URL, device: RemoteGatewayDeviceSummary, issuedAt: Date) -> String? {
        guard let encoded = try? ConversationEventCoding.makeEncoder().encode(issuedAt),
              let installedDate = try? ConversationEventCoding.makeDecoder().decode(Date.self, from: encoded)
        else { return nil }
        return scope(gatewayURL: gatewayURL, device: device, installedDate: installedDate)
    }

    private static func scope(gatewayURL: URL, device: RemoteGatewayDeviceSummary, installedDate: Date) -> String? {
        guard device.scopes.contains(.read) else { return nil }
        let tuple = PairingTuple(gatewayURL: gatewayURL.absoluteString, deviceID: device.id, credentialCreatedAt: installedDate)
        // Both paths now have the exact date decoded from the installed
        // representation. Formatting it as ISO 8601 again can truncate it.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(tuple) else { return nil }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

/// All file and Keychain operations share one queue. The short revision lock
/// also fences the final rename against a newer save or route/pairing change.
private final class CoordinatorPreviewDisk: Sendable {
    enum SaveOutcome: Sendable {
        case saved(UUID)
        case noPage
        case failed
    }

    private let directory: URL
    private let securityClient: any MobileCredentialSecurityClient
    private let locator: KeychainItemLocator
    private let removeDirectory: @Sendable (URL) throws -> Void
    private let queue = DispatchQueue(label: "com.giantthings.toastty.coordinator-preview", qos: .utility)
    private let revision = Mutex(UUID())

    init(
        directory: URL,
        securityClient: any MobileCredentialSecurityClient,
        tokenAccount: String,
        removeDirectory: @escaping @Sendable (URL) throws -> Void
    ) {
        self.directory = directory
        self.securityClient = securityClient
        self.locator = KeychainItemLocator(
            service: "com.giantthings.toastty.mobile.coordinator-preview",
            account: tokenAccount,
            synchronizable: .nonSynchronizable
        )
        self.removeDirectory = removeDirectory
    }

    func advanceRevision() -> UUID {
        revision.withLock { current in
            current = UUID()
            return current
        }
    }

    func isCurrentRevision(_ expected: UUID) -> Bool {
        revision.withLock { $0 == expected }
    }

    func read(scope: String, token: UUID) async -> CoordinatorPreviewPage? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.readPage(scope: scope, token: token))
            }
        }
    }

    func save(
        scope: String,
        revision expected: UUID,
        existingToken: UUID?,
        conversationID: UUID,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        confirmedAt: Date,
        events: [CompatibleConversationEvent]
    ) async -> SaveOutcome {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.isCurrentRevision(expected) else {
                    continuation.resume(returning: .failed)
                    return
                }
                let page = CoordinatorPreviewPage.project(
                    conversationID: conversationID,
                    projectionRunID: projectionRunID,
                    projectionGeneration: projectionGeneration,
                    confirmedAt: confirmedAt,
                    events: events
                )
                continuation.resume(returning: self.savePage(page, scope: scope, existingToken: existingToken, revision: expected))
            }
        }
    }

    func invalidate(completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
        queue.async { completion(self.invalidateSlot()) }
    }

    func invalidateNow() -> Bool {
        queue.sync { invalidateSlot() }
    }

    private func invalidateSlot() -> Bool {
        // A surviving protected file is ineligible after the generation is
        // gone. If Keychain is unavailable, erasing the directory also revokes
        // eligibility. Neither the token nor the page is a credential.
        let status = securityClient.delete(locator)
        let invalidatedToken = status == errSecSuccess || status == errSecItemNotFound
        do {
            try removeDirectory(directory)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return true
        } catch {
            return invalidatedToken
        }
    }

    private func readPage(scope: String, token: UUID) -> CoordinatorPreviewPage? {
        guard case .data(let tokenData) = securityClient.copy(locator),
              Self.decodeToken(tokenData) == token,
              let file = try? FileHandle(forReadingFrom: fileURL(scope: scope)) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: CoordinatorPreviewPage.maximumFileBytes + 1),
              data.count <= CoordinatorPreviewPage.maximumFileBytes,
              let record = try? JSONDecoder().decode(CoordinatorPreviewRecord.self, from: data) else { return nil }
        let now = Date()
        if record.scope == scope, record.token == token,
           record.confirmedAt.addingTimeInterval(CoordinatorPreviewPage.lifetime) <= now {
            // The process may have been suspended at the deadline. Remove
            // the expired bytes on the same queue that publishes replacements.
            try? FileManager.default.removeItem(at: fileURL(scope: scope))
            return nil
        }
        return record.page(scope: scope, token: token, at: now)
    }

    private func savePage(
        _ page: CoordinatorPreviewPage, scope: String, existingToken: UUID?, revision expected: UUID
    ) -> SaveOutcome {
        guard page.isFresh(at: Date()), !page.rows.isEmpty else { return .noPage }
        guard isCurrentRevision(expected), let token = tokenForFreshSave(existingToken: existingToken) else { return .failed }
        guard let data = CoordinatorPreviewRecord.encode(page: page, scope: scope, token: token) else {
            return .noPage
        }
        let fileManager = FileManager.default
        let destination = fileURL(scope: scope)
        let temporary = directory.appending(path: ".\(UUID().uuidString).tmp")
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in try fileManager.contentsOfDirectory(atPath: directory.path) where name != destination.lastPathComponent {
                try? fileManager.removeItem(at: directory.appending(path: name))
            }
            guard fileManager.createFile(atPath: temporary.path, contents: nil) else { return .failed }
            defer { try? fileManager.removeItem(at: temporary) }
            try fileManager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temporary.path)
            let file = try FileHandle(forWritingTo: temporary)
            defer { try? file.close() }
            try file.write(contentsOf: data)
            try file.synchronize()
            return revision.withLock { current in
                guard current == expected, page.isFresh(at: Date()) else { return .failed }
                // The staged file is protected before any content is written.
                // A same-directory rename publishes it atomically.
                return rename(temporary.path, destination.path) == 0 ? .saved(token) : .failed
            }
        } catch {
            return .failed
        }
    }

    private func fileURL(scope: String) -> URL {
        directory.appending(path: scope, directoryHint: .notDirectory)
    }

    private func tokenForFreshSave(existingToken: UUID?) -> UUID? {
        let token = UUID()
        let data = Data(token.uuidString.utf8)
        switch securityClient.copy(locator) {
        case .data(let existing):
            if let existingToken, Self.decodeToken(existing) == existingToken { return existingToken }
            return securityClient.update(locator, data: data) == errSecSuccess ? token : nil
        case .status(errSecItemNotFound):
            let status = securityClient.add(KeychainItemToAdd(locator: locator, data: data))
            return status == errSecSuccess ? token : nil
        case .status:
            return nil
        }
    }

    private static func decodeToken(_ data: Data) -> UUID? {
        guard data.count == 36, let value = String(data: data, encoding: .utf8) else { return nil }
        return UUID(uuidString: value)
    }
}

private struct CoordinatorPreviewRecord: Codable {
    struct Row: Codable {
        let sequence: UInt64
        let role: CoordinatorPreviewRow.Role
        let occurredAt: Date
        let text: String
    }

    static let currentVersion = 1
    let version: Int
    let scope: String
    let token: UUID
    let conversationID: UUID
    let projectionRunID: RemoteProjectionRunID
    let projectionGeneration: UInt64
    let confirmedAt: Date
    var rows: [Row]

    static func encode(page: CoordinatorPreviewPage, scope: String, token: UUID) -> Data? {
        var record = Self(
            version: currentVersion,
            scope: scope,
            token: token,
            conversationID: page.conversationID,
            projectionRunID: page.projectionRunID,
            projectionGeneration: page.projectionGeneration,
            confirmedAt: page.confirmedAt,
            rows: []
        )
        let encoder = JSONEncoder()
        guard let emptyRecord = try? encoder.encode(record) else { return nil }
        var size = emptyRecord.count
        for row in page.rows.reversed() {
            let row = Row(sequence: row.id.sequence, role: row.role, occurredAt: row.occurredAt, text: row.text)
            guard let data = try? encoder.encode(row) else { return nil }
            size += data.count + (record.rows.isEmpty ? 0 : 1) // The comma between rows.
            guard size <= CoordinatorPreviewPage.maximumFileBytes else { break }
            record.rows.append(row)
        }
        guard !record.rows.isEmpty else { return nil }
        record.rows.reverse()
        guard let encoded = try? encoder.encode(record), encoded.count <= CoordinatorPreviewPage.maximumFileBytes else {
            return nil
        }
        return encoded
    }

    func page(scope expectedScope: String, token expectedToken: UUID, at now: Date) -> CoordinatorPreviewPage? {
        guard version == Self.currentVersion, scope == expectedScope, token == expectedToken,
              (1...CoordinatorPreviewPage.maximumRows).contains(rows.count) else { return nil }
        var projected: [CoordinatorPreviewRow] = []
        var lastSequence: UInt64 = 0
        for row in rows {
            guard row.sequence > lastSequence,
                  CoordinatorPreviewPage.isValidTimestamp(row.occurredAt),
                  !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let id = ToasttyTranscriptRowID(
                projectionRunID: projectionRunID.rawValue,
                projectionGeneration: projectionGeneration,
                conversationID: conversationID,
                sequence: row.sequence
            )
            projected.append(CoordinatorPreviewRow(id: id, role: row.role, occurredAt: row.occurredAt, text: row.text))
            lastSequence = row.sequence
        }
        let page = CoordinatorPreviewPage(
            conversationID: conversationID,
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            confirmedAt: confirmedAt,
            rows: projected
        )
        return page.isFresh(at: now) ? page : nil
    }
}
