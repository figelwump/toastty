import CoreState
import CryptoKit
import Foundation
import RemoteProtocol

/// The newest page of the coordinator's conversation, and the messages with
/// its cards in the whole conversation with the user's replies: the chat
/// lists every card that waits.
struct CoordinatorTranscriptPage: Sendable {
    var events: ConversationEventPage
    var cardMessages: [ConversationEvent]
}

/// One disposable page for the coordinator in this runtime. The chat can
/// display it, but its old cursors and runtime state never enter a projection.
struct CoordinatorTranscriptPageCache: Sendable {
    let url: URL
    let nativeSessionID: String

    private struct Entry: Codable {
        let version: Int
        let nativeSessionID: String
        let path: String
        let provider: AgentKind
        let device: dev_t
        let inode: UInt64
        let length: UInt64
        let digest: Data
        let page: ConversationEventPage
        /// Absent in a file from before the chat listed its waiting cards.
        /// Version 2 keeps the user's replies with them.
        let cardMessages: [ConversationEvent]?
    }

    private static let maximumBytes = 8 * 1024 * 1024
    /// A page from version 1 has no replies with its messages with cards:
    /// its rows of cards would show cards that the user replied to.
    static let version = 2

    /// Verify the bytes that produced the page. New records may have been
    /// appended since quit. A rewrite, shrink or replacement is a cache miss.
    func read(
        from handle: FileHandle, path: String, conversationID: RemoteConversationID, provider: AgentKind
    ) -> CoordinatorTranscriptPage? {
        guard let cached = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? cached.close() }
        guard let data = try? cached.read(upToCount: Self.maximumBytes + 1), data.count <= Self.maximumBytes,
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.version == Self.version, entry.nativeSessionID == nativeSessionID,
              entry.path == path, entry.page.conversationID == conversationID, entry.provider == provider,
              let file = Self.fileStatus(handle), file.st_dev == entry.device, UInt64(file.st_ino) == entry.inode,
              file.st_size >= 0, UInt64(file.st_size) >= entry.length else { return nil }
        var digest = SHA256()
        // Positional reads leave the replay reader at byte zero, including
        // when verification fails partway through the saved prefix.
        var buffer = Data(count: Int(min(entry.length, 1024 * 1024)))
        var position: UInt64 = 0
        while position < entry.length {
            guard !Task.isCancelled else { return nil }
            let count = Int(min(entry.length - position, UInt64(buffer.count)))
            let readCount = buffer.withUnsafeMutableBytes { bytes in
                pread(handle.fileDescriptor, bytes.baseAddress, count, off_t(position))
            }
            guard readCount > 0 else { return nil }
            digest.update(data: buffer.prefix(readCount))
            position += UInt64(readCount)
        }
        var current = stat()
        guard Data(digest.finalize()) == entry.digest, stat(path, &current) == 0,
              current.st_dev == file.st_dev, current.st_ino == file.st_ino,
              current.st_size == file.st_size,
              current.st_ctimespec.tv_sec == file.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == file.st_ctimespec.tv_nsec else { return nil }
        return CoordinatorTranscriptPage(events: entry.page, cardMessages: entry.cardMessages ?? [])
    }

    func save(
        _ page: CoordinatorTranscriptPage, for handle: FileHandle, path: String, provider: AgentKind,
        length: UInt64, digest: SHA256
    ) {
        guard !Task.isCancelled, let file = Self.fileStatus(handle) else { return }
        let entry = Entry(
            version: Self.version, nativeSessionID: nativeSessionID, path: path, provider: provider,
            device: file.st_dev, inode: UInt64(file.st_ino), length: length, digest: Data(digest.finalize()), page: page.events,
            cardMessages: page.cardMessages
        )
        guard let data = try? JSONEncoder().encode(entry), data.count <= Self.maximumBytes else { return }
        // The page contains messages. Create the temporary file with private
        // permissions before writing any content, then replace the cache atomically.
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { return }
        let temporary = directory.appendingPathComponent(".coordinator-page-\(UUID())")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { return }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try writer.write(contentsOf: data)
            try writer.close()
            if !Task.isCancelled { _ = rename(temporary.path, url.path) }
        } catch {
            // The provider transcript is authoritative; a failed save costs one replay.
        }
    }

    private static func fileStatus(_ handle: FileHandle) -> stat? {
        var info = stat()
        return fstat(handle.fileDescriptor, &info) == 0 ? info : nil
    }
}
