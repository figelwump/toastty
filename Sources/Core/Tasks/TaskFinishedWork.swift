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

    /// The command that puts new work in a new task, for the message below.
    public static let newTaskCommand = #"toastty task create "<one-line summary>" --start-work --prompt-file <brief.md>"#

    /// Why linking a pull request to a finished task was refused.
    public static func linkRefusal(_ reason: Reason, pullRequestURL: String?) -> String {
        "\(finishedSentence(reason, pullRequestURL: pullRequestURL)) It cannot link another pull request. "
            + "New work goes in a new task, not in this one. When the user asked for the work, run "
            + "`\(newTaskCommand)` with a brief that says what to do, and report the new task. Otherwise report the work "
            + "to the user with a suggested brief."
    }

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
