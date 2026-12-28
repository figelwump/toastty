import Foundation
import Glibc
import Testing
@testable import ToasttyAppLogic

struct FileItemMetadataTests {
    @Test func matchesFoundationForFilesLinksAndDanglingLinks() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("transcript π.jsonl")
        let link = root.appendingPathComponent("link")
        #expect(FileItemMetadata(path: file.path) == nil)
        try Data("one\ntwo\n".utf8).write(to: file)
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        let stamp = timespec(tv_sec: 1_600_123_456, tv_nsec: 123_456_789)
        try #require(utimensat(AT_FDCWD, file.path, [stamp, stamp], 0) == 0)

        func check(_ url: URL) throws {
            let expected = try manager.attributesOfItem(atPath: url.path)
            let actual = try FileItemMetadata(reading: url.path)
            let identity = try #require(actual.identity)
            #expect(identity.deviceNumber == (expected[.systemNumber] as? NSNumber)?.uint64Value)
            #expect(identity.fileNumber == (expected[.systemFileNumber] as? NSNumber)?.uint64Value)
            #expect(actual.byteCount == (expected[.size] as? NSNumber)?.uint64Value)
            #expect(actual.modificationDate == (expected[.modificationDate] as? Date))
            #expect(actual.creationDate == (expected[.creationDate] as? Date))
            #expect(actual.type == (expected[.type] as? FileAttributeType))
            #expect(actual.permissions == (expected[.posixPermissions] as? NSNumber)?.intValue)
        }
        try check(root)
        try check(file)
        try check(link)
        try manager.removeItem(at: file)
        #expect(FileItemMetadata(path: file.path) == nil)
        try check(link)
    }

    @Test func pluginStagingPreservesDirectoryModeAndRejectsLinkedContent() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let copy = root.appendingPathComponent("copy")
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.setAttributes([.posixPermissions: 0o750], ofItemAtPath: source.path)
        try Data("plugin".utf8).write(to: source.appendingPathComponent("file"))
        try manager.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "file")
        try BundledResourceCopier.copyItem(at: source, to: copy, fileManager: manager)
        #expect(FileItemMetadata(path: copy.path)?.permissions == 0o750)
        let link = copy.appendingPathComponent("link")
        #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == "file")
        #expect(throws: ToasttyAgentPluginBundleError.symbolicLink(link.path)) {
            try ToasttyAgentPluginBundle.contentDigest(rootURL: copy, fileManager: manager)
        }
    }
}
