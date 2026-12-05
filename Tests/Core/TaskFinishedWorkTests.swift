import CoreState
import Foundation
import Testing

struct TaskFinishedWorkTests {
    @Test func reasonNamesTheStrongestFinish() {
        let now = Date()
        #expect(TaskFinishedWork.reason(mergedAt: nil, doneAt: nil, archivedAt: nil, isRelease: false) == nil)
        #expect(TaskFinishedWork.reason(mergedAt: nil, doneAt: now, archivedAt: nil, isRelease: false) == .done)
        #expect(TaskFinishedWork.reason(mergedAt: now, doneAt: now, archivedAt: nil, isRelease: false) == .merged)
        #expect(TaskFinishedWork.reason(mergedAt: now, doneAt: now, archivedAt: now, isRelease: false) == .archived)
        // A release's preparation pull request merges in the middle of the
        // release, which keeps its own rules for that link.
        #expect(TaskFinishedWork.reason(mergedAt: now, doneAt: now, archivedAt: nil, isRelease: true) == nil)
    }

    @Test func linkRefusalNamesTheMergedPullRequestAndTheNewTaskCommand() {
        let url = "https://github.com/example/gusset/pull/31"
        let refusal = TaskFinishedWork.linkRefusal(.merged, pullRequestURL: url)
        #expect(refusal.hasPrefix("This task is finished: its pull request \(url) merged. It cannot link another pull request."))
        #expect(refusal.contains(TaskFinishedWork.newTaskCommand))
        #expect(TaskFinishedWork.linkRefusal(.done, pullRequestURL: nil)
            .hasPrefix("This task is finished: it is marked Done."))
    }
}
