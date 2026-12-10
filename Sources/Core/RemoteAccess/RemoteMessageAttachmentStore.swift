import Foundation
import RemoteProtocol
import Darwin

/// Private, bounded files whose lifetime outlasts terminal delivery. Use from
/// a serial worker/actor: no filesystem work belongs in the final input gate.
public actor RemoteMessageAttachmentStore {
    public struct Staged: Sendable {
        public let directory: URL
        public let files: [URL]

        public func deliveryText(for request: RemoteMessageSendRequest) -> String {
            deliveryText(text: request.text)
        }

        public func deliveryText(text: String) -> String {
            Self.deliveryText(text: text, paths: files.map(\.path))
        }

        /// `text` followed by the attached files, each as a path in a code
        /// span on its own line. With no path, `text` alone.
        public static func deliveryText(text: String, paths: [String]) -> String {
            RemoteAttachmentDeliveryText.text(text, paths: paths)
        }
    }

    public enum StorageError: Error { case unavailable, invalidAttachments }
    public static let retention: TimeInterval = 7 * 24 * 60 * 60
    public static let maximumStoredBytes = 256 * 1024 * 1024
    private let root: URL
    private let maximumBytes: Int
    /// The folders of the uploads that messages in the send queue name. In
    /// memory, as that queue is.
    private var queuedUploads: Set<String> = []
    /// The folders of the uploads that messages waiting outside the send
    /// queue name now.
    private let otherWaitingUploads: @Sendable () async -> Set<String>

    public init(
        root: URL,
        maximumBytes: Int = maximumStoredBytes,
        otherWaitingUploads: @escaping @Sendable () async -> Set<String> = { [] }
    ) {
        self.root = root
        self.maximumBytes = maximumBytes
        self.otherWaitingUploads = otherWaitingUploads
    }

    /// With `forQueuedMessage`, the upload stays until `release` or
    /// `discard`, however long its message waits.
    public func stage(
        _ attachments: [RemoteMessageAttachment],
        forQueuedMessage: Bool = false,
        at date: Date = Date()
    ) async throws -> Staged {
        guard !attachments.isEmpty, RemoteAttachmentPolicy.validationError(for: attachments) == nil else {
            throw StorageError.invalidAttachments
        }
        let otherWaiting = await otherWaitingUploads()
        try prepareRoot()
        let used = try sweepAndMeasure(keeping: otherWaiting, at: date)
        guard attachments.reduce(used, { $0 + $1.data.count }) <= maximumBytes else { throw StorageError.unavailable }
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw StorageError.unavailable }
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: directory) } }
        var files: [URL] = []
        for attachment in attachments {
            let ext = (attachment.filename as NSString).pathExtension.lowercased()
            let file = directory.appendingPathComponent(UUID().uuidString + "." + ext)
            let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw StorageError.unavailable }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: attachment.data)
            try handle.close()
            files.append(file)
        }
        success = true
        if forQueuedMessage { queuedUploads.insert(directory.lastPathComponent) }
        return Staged(directory: directory, files: files)
    }

    /// The queued message that named the upload left the queue, and the
    /// files must stay for who reads them now, such as the agent that got
    /// the message. `retention` starts again at `date`.
    public func release(_ staged: Staged, at date: Date = Date()) {
        let upload = staged.directory.lastPathComponent
        guard queuedUploads.remove(upload) != nil else { return }
        renew([upload], at: date)
    }

    /// `retention` starts again at `date` for these uploads, by folder name.
    /// Not on the actor: a caller whose message stops naming an upload
    /// renews it in the same step, so no sweep comes between the two.
    public nonisolated func renew(_ uploads: Set<String>, at date: Date = Date()) {
        for upload in uploads where UUID(uuidString: upload) != nil {
            let directory = root.appendingPathComponent(upload, isDirectory: true)
            guard isOwnedDirectory(directory) else { continue }
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: directory.path)
        }
    }

    public func discard(_ staged: Staged) {
        queuedUploads.remove(staged.directory.lastPathComponent)
        #if os(Linux)
        // corelibs URL equality is sensitive to a trailing slash on `root`.
        let isRootChild = staged.directory.deletingLastPathComponent().standardizedFileURL.path
            == root.standardizedFileURL.path
        #else
        let isRootChild = staged.directory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL
        #endif
        guard isRootChild,
              UUID(uuidString: staged.directory.lastPathComponent) != nil,
              isOwnedDirectory(staged.directory) else { return }
        try? FileManager.default.removeItem(at: staged.directory)
    }

    public func cleanup(at date: Date = Date()) async throws {
        let otherWaiting = await otherWaitingUploads()
        try prepareRoot()
        _ = try sweepAndMeasure(keeping: otherWaiting, at: date)
    }

    private func prepareRoot() throws {
        // Runtime paths choose the parent; only this leaf is attachment-owned.
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if mkdir(root.path, 0o700) != 0 && errno != EEXIST { throw StorageError.unavailable }
        guard isOwnedDirectory(root), chmod(root.path, 0o700) == 0 else { throw StorageError.unavailable }
    }

    private nonisolated func isOwnedDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == getuid()
    }

    /// Removes the uploads older than `retention`. An upload that a waiting
    /// message names stays at any age.
    private func sweepAndMeasure(keeping otherWaiting: Set<String>, at date: Date) throws -> Int {
        let waiting = queuedUploads.union(otherWaiting)
        var total = 0
        for directory in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard UUID(uuidString: directory.lastPathComponent) != nil, isOwnedDirectory(directory) else { continue }
            var info = stat()
            guard lstat(directory.path, &info) == 0 else { throw StorageError.unavailable }
            if waiting.contains(directory.lastPathComponent) == false,
               date.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > Self.retention {
                // Foundation removes symlinks themselves; it does not traverse
                // their targets. Only generated direct-child directories qualify.
                try FileManager.default.removeItem(at: directory)
                continue
            }
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                var fileInfo = stat()
                guard lstat(file.path, &fileInfo) == 0,
                      (fileInfo.st_mode & S_IFMT) == S_IFREG,
                      fileInfo.st_uid == getuid(), fileInfo.st_size >= 0 else { throw StorageError.unavailable }
                guard fileInfo.st_size <= Self.maximumStoredBytes else { throw StorageError.unavailable }
                total += Int(fileInfo.st_size)
            }
        }
        return total
    }
}
