import CoreState
import Foundation
import RemoteProtocol

/// Toastty's copies of the files that the user attached to a message for
/// the coordinator, in one folder for each message.
///
/// The folder is in the coordinator's own folder, the agent's working
/// directory, so the agent can read the files with no extra permission.
/// A copy stays after its message was typed: the coordinator reads it then,
/// and passes it on to the task it creates. Toastty removes a copy when the
/// user removes the waiting message that owns its folder, and otherwise
/// after `retention`.
struct CoordinatorAttachments: Sendable {
    static let directoryName = "attachments"
    static let retention: TimeInterval = 7 * 24 * 60 * 60

    /// `<the coordinator's folder>/attachments`.
    let directoryURL: URL

    init(coordinatorDirectoryURL: URL) {
        directoryURL = coordinatorDirectoryURL.appending(path: Self.directoryName, directoryHint: .isDirectory)
    }

    /// Copies `files` into the folder of message `messageID`, and returns
    /// the copies. Each copy takes its name from `names`, in the order of
    /// `files`, or else from its file. On a failure nothing of the message
    /// stays.
    func stage(_ files: [URL], names: [String]? = nil, messageID: UUID) throws -> [URL] {
        guard files.isEmpty == false else { return [] }
        guard names == nil || names?.count == files.count else {
            throw CoordinatorError("Toastty could not copy the attached files: their names do not match them.")
        }
        guard files.count <= TaskRecord.maximumAttachmentCount else {
            throw CoordinatorError("Attach at most \(TaskRecord.maximumAttachmentCount) files.")
        }
        let fileManager = FileManager.default
        let folder = folderURL(messageID: messageID.uuidString)
        // Only a folder that this call made is removed on a failure.
        var madeFolder = false
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
            ignoreInGit()
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: false)
            madeFolder = true
            var copies: [URL] = []
            var usedNames: Set<String> = []
            for (index, file) in files.enumerated() {
                let name = names?[index] ?? file.lastPathComponent
                let size = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard size.isRegularFile == true else {
                    throw CoordinatorError("\(name) is not a file.")
                }
                guard (size.fileSize ?? 0) <= TaskCoordinator.maximumAttachmentBytes else {
                    throw CoordinatorError(
                        "\(name) is larger than \(TaskCoordinator.maximumAttachmentBytes / 1024 / 1024) MB."
                    )
                }
                let copy = folder.appending(
                    path: Self.uniqueName(Self.fileName(name), among: &usedNames),
                    directoryHint: .notDirectory
                )
                try fileManager.copyItem(at: file, to: copy)
                copies.append(copy)
            }
            return copies
        } catch {
            if madeFolder { try? fileManager.removeItem(at: folder) }
            if let error = error as? CoordinatorError { throw error }
            throw CoordinatorError("Toastty could not copy the attached files: \(error.localizedDescription)")
        }
    }

    /// Removes the folders that a message owns, by name
    /// (`CoordinatorController.QueuedEntry.attachmentFolders`). The text of a
    /// message never decides what goes: a list of files in it can name the
    /// folder of another message. Only a name that is a message's ID
    /// counts, so nothing outside `directoryURL` can go. A folder that is
    /// not there is removed already.
    func discard(folders: some Sequence<String>) {
        for name in Set(folders) where UUID(uuidString: name) != nil {
            try? FileManager.default.removeItem(at: folderURL(messageID: name))
        }
    }

    /// The name of the message folder that holds `url`, a copy that
    /// `isStagedCopy` accepts, or `nil` for any other file.
    func folderName(of url: URL) -> String? {
        guard isStagedCopy(url) else { return nil }
        return url.standardizedFileURL.deletingLastPathComponent().lastPathComponent
    }

    /// Whether message `messageID` has copies here. A refused message keeps
    /// none, and Remove deletes them, so a message with copies was sent or
    /// still waits.
    func hasCopies(messageID: String) -> Bool {
        FileManager.default.fileExists(atPath: folderURL(messageID: messageID).path)
    }

    /// The folders in `directory` that `text` names in paths, for a directory
    /// that has one folder for each message, named by a UUID: this one, or
    /// the one with paired devices' uploads.
    static func folders(in directory: URL, namedIn text: String) -> Set<String> {
        let path = directory.path(percentEncoded: false)
        let prefix = path.hasSuffix("/") ? path : path + "/"
        var ids: Set<String> = []
        var remainder = text[...]
        while let found = remainder.range(of: prefix) {
            let id = String(remainder[found.upperBound...].prefix(36))
            if UUID(uuidString: id) != nil { ids.insert(id) }
            remainder = remainder[found.upperBound...]
        }
        return ids
    }

    /// Whether `url` is a file in the folder of one message here: a copy
    /// that a message named, which can go into the chat's field again.
    func isStagedCopy(_ url: URL) -> Bool {
        let file = url.standardizedFileURL
        let folder = file.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().path == directoryURL.standardizedFileURL.path,
              UUID(uuidString: folder.lastPathComponent) != nil else { return false }
        return (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }

    /// Checks copies that a new message names again, after an edit: each
    /// must still be a file in the folder of a message here.
    func checkStaged(_ files: [URL]) throws {
        for file in files where isStagedCopy(file) == false {
            throw CoordinatorError("\(file.lastPathComponent) is no longer attached. Remove it and attach the file again.")
        }
    }

    /// Removes the folders older than `retention`, except those in `kept`:
    /// the folders that messages still need, by name. These are the messages
    /// that wait, and the ones that a quit cut off.
    func removeExpired(keeping kept: Set<String>, now: Date = Date()) {
        let fileManager = FileManager.default
        guard let folders = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        ) else { return }
        for folder in folders {
            let name = folder.lastPathComponent
            guard UUID(uuidString: name) != nil, kept.contains(name) == false,
                  let values = try? folder.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]),
                  values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > Self.retention else { continue }
            try? fileManager.removeItem(at: folder)
        }
    }

    private func folderURL(messageID: String) -> URL {
        directoryURL.appending(path: messageID, directoryHint: .isDirectory)
    }

    /// The coordinator's folder is a git repository for the policy. A
    /// `.gitignore` inside the attachments keeps them out of it, also in a
    /// repository that the user made.
    private func ignoreInGit() {
        let url = directoryURL.appending(path: ".gitignore", directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: url.path) == false else { return }
        try? Data("*\n".utf8).write(to: url)
    }

    /// The name of a copy. The coordinator writes the path into a command
    /// (`task create --file`), so the name holds only letters, digits,
    /// `.`, `_` and `-`: nothing that a shell or a code span reads as more
    /// than a name.
    static func fileName(_ name: String) -> String {
        var cleaned = String(name.unicodeScalars.map { scalar -> Character in
            let isSafe = scalar.properties.isAlphabetic
                || scalar.properties.numericType != nil
                || scalar == "." || scalar == "_" || scalar == "-"
            return isSafe ? Character(scalar) : "-"
        })
        // No hidden file, and no name that is only dots.
        while cleaned.hasPrefix(".") || cleaned.hasPrefix("-") { cleaned.removeFirst() }
        if cleaned.count > 120 {
            let ext = (cleaned as NSString).pathExtension
            cleaned = String(cleaned.prefix(100)) + (ext.isEmpty || ext.count > 16 ? "" : "." + ext)
        }
        return cleaned.isEmpty ? "attachment" : cleaned
    }

    private static func uniqueName(_ name: String, among used: inout Set<String>) -> String {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = name
        var number = 2
        while used.insert(candidate.lowercased()).inserted == false {
            candidate = ext.isEmpty ? "\(base)-\(number)" : "\(base)-\(number).\(ext)"
            number += 1
        }
        return candidate
    }
}
