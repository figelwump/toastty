import Foundation

/// The temporary folders a task leaves behind, and when Toastty removes
/// them. Once the task is Done or Archived (`TaskAttachmentRetention.isFinished`)
/// and its task space is closed, Toastty removes the folders it can prove
/// belong to the task:
///
/// - `toastty-task-<task ID>` in a temporary directory: the folder
///   `task.get` gives the task's agent for its temporary files.
/// - Claude Code's per-conversation folder,
///   `claude-<uid>/<project>/<conversation ID>`, for the conversations the
///   record names, and for the conversations whose transcript shows they
///   ran in the task's worktree.
///
/// Nothing else in a temporary directory is attributed to a task: a file
/// an agent wrote to a fixed path such as `/tmp/report.png` stays. A
/// folder a running process has open, or one a kept Scratchpad links to,
/// also stays.
public enum TaskTemporaryFiles {
    /// The name of the task's own temporary folder.
    public static func taskDirectoryName(taskID: UUID) -> String {
        "toastty-task-\(taskID.uuidString)"
    }

    /// The folder `task.get` gives the task's agent: in the first
    /// temporary directory Toastty cleans.
    public static func taskDirectoryPath(taskID: UUID, temporaryRoots: [String]) -> String? {
        temporaryRoots.first.map { join($0, taskDirectoryName(taskID: taskID)) }
    }

    /// Claude Code's folder for one user's conversations in a temporary
    /// directory.
    public static func claudeDirectoryName(userID: UInt32) -> String {
        "claude-\(userID)"
    }

    /// The folder name Claude Code gives a working directory, under both
    /// its temporary folder and its `projects` folder: every character
    /// other than an ASCII letter or digit becomes `-`.
    public static func claudeProjectName(forDirectory path: String) -> String {
        String(path.unicodeScalars.map { scalar -> Character in
            let value = scalar.value
            let isDigit = (0x30...0x39).contains(value)
            let isLetter = (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value)
            return isDigit || isLetter ? Character(scalar) : "-"
        })
    }

    /// The provider conversations the record names as the task's own: the
    /// session setup launched, a fork's own conversation, the session that
    /// moved into the worktree, and the one that continues there. A
    /// conversation the task forked from belongs to its creator and is
    /// left out.
    public static func ownConversationIDs(_ record: TaskRecord) -> Set<String> {
        var ids: Set<String> = []
        if let forkConversationID = record.operation.agentLaunch?.forkConversationID {
            ids.insert(forkConversationID)
        }
        if let nativeConversationID = record.operation.worktreeSession?.nativeConversationID {
            ids.insert(nativeConversationID)
        }
        // `startWork.source` is the creator's session when the task forked
        // it; it is the task's own only when setup launched it here.
        if let source = record.startWork?.source,
           let conversationID = source.conversationID,
           source.sessionID == record.operation.agentLaunch?.sessionID,
           record.forkSource?.conversationID != conversationID {
            ids.insert(conversationID)
        }
        if let forkSourceID = record.forkSource?.conversationID {
            ids.remove(forkSourceID)
        }
        return Set(ids.filter(isSafeName))
    }

    /// Whether a Claude Code transcript's opening shows that the
    /// conversation ran in `directory` or below it. Claude Code saves the
    /// working directory as `"cwd":"<path>"` on its messages.
    public static func transcriptRan(in directory: String, transcriptPrefix: String) -> Bool {
        let encoded = jsonStringBody(directory)
        return transcriptPrefix.contains("\"cwd\":\"\(encoded)\"")
            || transcriptPrefix.contains("\"cwd\":\"\(encoded)/")
    }

    /// A single path component that names a folder Toastty may remove: no
    /// separators, no `.` or `..`, and not empty.
    public static func isSafeName(_ name: String) -> Bool {
        name.isEmpty == false && name != "." && name != ".." && name.contains("/") == false
            && name.contains("\0") == false
    }

    /// Whether `path` is `directory` or inside it.
    public static func path(_ path: String, isWithin directory: String) -> Bool {
        let base = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        return path == base || path.hasPrefix(base + "/")
    }

    public static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    /// The JSON string encoding of `value` without its quotes, as
    /// `JSONSerialization` writes it for Claude Code's transcripts:
    /// backslashes and quotes escaped, `/` left as it is.
    static func jsonStringBody(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }
}

/// What Toastty did with a finished task's temporary folders. Saved after
/// each pass; a pass runs again while `finishedAt` is `nil`, so a folder
/// that was open the last time is checked again.
public struct TaskTemporaryFilesCleanup: Codable, Equatable, Sendable {
    public struct Kept: Codable, Equatable, Sendable {
        public enum Reason: String, Codable, Sendable {
            /// A running process had a file in it open, or used it as its
            /// working directory. The next pass checks again.
            case inUse
            /// A kept Scratchpad document names a path in it: evidence a
            /// report links to.
            case linkedFromScratchpad
            /// Removing it failed. The next pass tries again.
            case removeFailed
        }

        public var path: String
        public var reason: Reason
        public var detail: String?

        public init(path: String, reason: Reason, detail: String? = nil) {
            self.path = path
            self.reason = reason
            self.detail = detail
        }
    }

    /// The folders removed, over all passes.
    public var removed: [String]
    /// The folders the last pass kept, and why.
    public var kept: [Kept]
    public var lastPassAt: Date
    /// Set when no pass is left to run: nothing was in use or failed.
    public var finishedAt: Date?

    public init(removed: [String] = [], kept: [Kept] = [], lastPassAt: Date, finishedAt: Date? = nil) {
        self.removed = removed
        self.kept = kept
        self.lastPassAt = lastPassAt
        self.finishedAt = finishedAt
    }

    /// Whether a later pass should look at the task again.
    public var needsAnotherPass: Bool {
        finishedAt == nil
    }
}
