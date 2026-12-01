import Foundation

/// The rule that a finished task takes no new pull request. A task is
/// finished once its pull request merged, the user marked it Done, or it was
/// archived. New work then goes in a new task, so that each pull request has
/// an open task that can merge it.
///
/// A release task is left out: its preparation pull request merges in the
/// middle of the release, and it has its own rules for that link.
public enum TaskFinishedWork {
    public enum Reason: Equatable, Sendable {
        case merged
        case done
        case archived
    }

    /// Why the task is finished, or nil while it can still take a pull
    /// request.
    public static func reason(
        mergedAt: Date?,
        doneAt: Date?,
        archivedAt: Date?,
        isRelease: Bool
    ) -> Reason? {
        guard isRelease == false else { return nil }
        if archivedAt != nil { return .archived }
        if mergedAt != nil { return .merged }
        if doneAt != nil { return .done }
        return nil
    }

    public static func reason(for record: TaskRecord) -> Reason? {
        reason(
            mergedAt: record.mergedAt,
            doneAt: record.doneAt,
            archivedAt: record.archivedAt,
            isRelease: record.release != nil
        )
    }

    /// The command that puts new work in a new task, for the messages
    /// below.
    public static let newTaskCommand = #"toastty task create "<one-line summary>" --start-work --prompt-file <brief.md>"#

    /// Why linking a pull request to a finished task was refused.
    public static func linkRefusal(_ reason: Reason, pullRequestURL: String?) -> String {
        "\(finishedSentence(reason, pullRequestURL: pullRequestURL)) It cannot link another pull request. "
            + newTaskSentence
    }

    /// Why `gh pr create` was refused in a finished task's agent session.
    public static func createRefusal(_ reason: Reason, pullRequestURL: String?) -> String {
        "\(finishedSentence(reason, pullRequestURL: pullRequestURL)) Its agent cannot open another pull request. "
            + newTaskSentence
    }

    /// Whether a `gh` command line, without the program name, opens a pull
    /// request: `gh pr create`, or its alias `gh pr new`.
    public static func opensPullRequest(ghArguments: [String]) -> Bool {
        guard ghArguments.count >= 2, ghArguments[0] == "pr" else { return false }
        return ghArguments[1] == "create" || ghArguments[1] == "new"
    }

    /// The refusal for `gh pr create`, read from the response of
    /// `toastty task get --json` for the calling session's task; nil when
    /// the task can open a pull request or the response is not a task.
    public static func createRefusal(taskGetResponse data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["ok"] as? Bool == true,
              let task = object["result"] as? [String: Any] else {
            return nil
        }
        func isSet(_ key: String) -> Bool {
            guard let value = task[key] else { return false }
            return value is NSNull == false
        }
        guard let reason = reason(
            mergedAt: isSet("mergedAt") ? .distantPast : nil,
            doneAt: isSet("doneAt") ? .distantPast : nil,
            archivedAt: isSet("archivedAt") ? .distantPast : nil,
            isRelease: isSet("release")
        ) else { return nil }
        return createRefusal(reason, pullRequestURL: task["pullRequestURL"] as? String)
    }

    private static let newTaskSentence = "New work goes in a new task, not in this one. When the user asked for the work, run "
        + "`\(newTaskCommand)` with a brief that says what to do, and report the new task. Otherwise report the work "
        + "to the user with a suggested brief."

    private static func finishedSentence(_ reason: Reason, pullRequestURL: String?) -> String {
        switch reason {
        case .merged:
            if let pullRequestURL {
                return "This task is finished: its pull request \(pullRequestURL) merged."
            }
            return "This task is finished: its pull request merged."
        case .done:
            return "This task is finished: it is marked Done."
        case .archived:
            return "This task is finished: it is archived."
        }
    }
}
