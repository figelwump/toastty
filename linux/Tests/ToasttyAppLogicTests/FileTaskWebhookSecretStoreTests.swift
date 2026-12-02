import Foundation
import Glibc
import Testing
@testable import ToasttyAppLogic

struct FileTaskWebhookSecretStoreTests {
    @Test func aReadErrorDoesNotReplaceExistingSecrets() throws {
        guard geteuid() != 0 else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("webhooks.json")
        let store = FileTaskWebhookSecretStore(fileURL: file)
        let existingID = UUID()
        let item = TaskWebhookKeychainItem(secret: "fixture-secret", approvedDigest: "fixture-digest")
        try store.setItem(item, for: existingID)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(throws: CocoaError.self) { try store.setItem(item, for: UUID()) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try store.item(for: existingID) == item)
    }
}
