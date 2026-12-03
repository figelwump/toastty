import CoreState
import Foundation
import Testing
@testable import ToasttyApp

/// The rules that place sidebar rows in Needs you, Ready to review,
/// Running and Idle, and
/// that keep the selected row from moving under the pointer.
@MainActor
struct SidebarBucketsTests {
    private typealias Candidate = SidebarBucketCandidate<String>

    /// A row named `name`, keyed by its name so that tests can refer to it.
    private func row(_ name: String, _ bucket: SidebarBucket, parent: String? = nil) -> Candidate {
        Candidate(key: key(name), bucket: bucket, parent: parent.map(key), payload: name)
    }

    private func key(_ name: String) -> SidebarRowKey {
        let bits = String(format: "%016lx", UInt(bitPattern: name.hashValue))
        return .task(.task(UUID(uuidString: "00000000-0000-0000-\(bits.prefix(4))-\(bits.dropFirst(4))")!))
    }

    private func names(_ entries: [SidebarBucketEntry<String>]) -> [String] {
        entries.map { entry in
            (entry.isLinkedChild ? "  " : "") + entry.payload
                + (entry.isGroupingParent ? " (parent)" : entry.isContext ? " (dimmed)" : "")
                + (entry.listsApartFromParent ? " ↖" : "")
        }
    }

    private func subspace(status: SidebarSubspacePresentation.RowStatus, stage: TaskStage?) -> SidebarSubspacePresentation.Row {
        SidebarSubspacePresentation.Row(
            id: UUID(), title: "Task", status: status, stage: stage, annotations: [:], summary: nil,
            spawningSessionID: nil, spawnerName: nil, sessions: []
        )
    }

    @Test func sessionsGoWhereTheirStateAsksForTheUser() {
        #expect(SidebarBucket.session(kind: .needsApproval, isUnread: false) == .needsYou)
        #expect(SidebarBucket.session(kind: .error, isUnread: false) == .needsYou)
        #expect(SidebarBucket.session(kind: .ready, isUnread: true) == .needsYou)
        // A finished turn that was read waits at the prompt.
        #expect(SidebarBucket.session(kind: .ready, isUnread: false) == .idle)
        #expect(SidebarBucket.session(kind: .working, isUnread: false) == .running)
        #expect(SidebarBucket.session(kind: .idle, isUnread: false) == .idle)
        // A sub-agent that waits for an approval puts its parent session in Needs you.
        #expect(SidebarBucket.session(kind: .working, isUnread: false, childNeedsAttention: true) == .needsYou)
    }

    @Test func taskSpacesTakeTheMoreUrgentOfTheirSessionsAndTheirStage() {
        // A failed setup needs the user although no agent asks anything.
        #expect(SidebarBucket.subspace(subspace(status: .idle, stage: .needsYou(.setupFailed(reason: "x")))) == .needsYou)
        #expect(SidebarBucket.subspace(subspace(status: .question, stage: .needsYou(.awaitingReply))) == .needsYou)
        // A review waits apart from what blocks an agent, also while the
        // turn that opened the pull request is unread.
        #expect(SidebarBucket.subspace(subspace(status: .review, stage: .needsYou(.review))) == .readyToReview)
        #expect(SidebarBucket.subspace(subspace(status: .review, stage: .needsYou(.readyForReview))) == .readyToReview)
        // An agent that asks for an approval in a task waiting for review
        // blocks it again.
        #expect(SidebarBucket.subspace(subspace(status: .needsApproval, stage: .needsYou(.agentNeedsInput))) == .needsYou)
        #expect(SidebarBucket.subspace(subspace(status: .needsApproval, stage: .needsYou(.review))) == .needsYou)
        #expect(SidebarBucket.subspace(subspace(status: .working, stage: .starting)) == .running)
        #expect(SidebarBucket.subspace(subspace(status: .idle, stage: .idle)) == .idle)
        // A working agent in a merged task space keeps the row in Running.
        #expect(SidebarBucket.subspace(subspace(status: .working, stage: .toShip)) == .running)
        // A subspace without a task uses its sessions only.
        #expect(SidebarBucket.subspace(subspace(status: .ready, stage: nil)) == .needsYou)
        #expect(SidebarBucket.subspace(subspace(status: .idle, stage: nil)) == .idle)
    }

    @Test func tasksWithoutATaskSpaceSplitReviewsFromWhatBlocksThem() {
        #expect(SidebarBucket(.needsYou(.review)) == .readyToReview)
        #expect(SidebarBucket(.needsYou(.readyForReview)) == .readyToReview)
        #expect(SidebarBucket(.needsYou(.awaitingReply)) == .needsYou)
        #expect(SidebarBucket(.needsYou(.agentFinished)) == .needsYou)
        #expect(SidebarBucket(.needsYou(.taskSpaceClosed)) == .needsYou)
        #expect(SidebarBucket(.starting) == .running)
        #expect(SidebarBucket(.toShip) == nil)
    }

    @Test func familiesListTogetherInTheMostUrgentBucketAndRowsKeepTheirOrder() {
        let candidates = [
            row("Plaid session", .idle),
            row("Parent", .running),
            row("Child asks", .needsYou, parent: "Parent"),
            row("Child idle", .idle, parent: "Parent"),
            row("Grandchild", .needsYou, parent: "Child asks"),
            row("Waitlist", .needsYou),
            row("Deploy", .running),
        ]
        let layout = SidebarBuckets.layout(candidates, pin: nil)
        // One level only: the grandchild lists as a row of its own.
        #expect(names(layout.entries(.needsYou)) == [
            "Parent (dimmed)", "  Child asks", "  Child idle (dimmed)", "Grandchild", "Waitlist",
        ])
        #expect(names(layout.entries(.running)) == ["Deploy"])
        #expect(names(layout.entries(.idle)) == ["Plaid session"])
        // Counts follow each row's own state, not where its family lists.
        #expect(SidebarBuckets.counts(candidates) == [.needsYou: 3, .running: 2, .idle: 2])
    }

    @Test func mergedChildrenFoldIntoOneLineAfterTheirParentsOpenChildren() {
        let candidates = [
            row("Parent", .needsYou),
            row("Merged A", .idle, parent: "Parent"),
            row("Open child", .running, parent: "Parent"),
            row("Merged B", .idle, parent: "Parent"),
            row("Grandchild merged", .idle, parent: "Open child"),
            row("Lone merged", .idle),
            row("Orphan merged", .idle, parent: "Closed parent"),
        ]
        let finished: Set = ["Merged A", "Merged B", "Grandchild merged", "Lone merged", "Orphan merged"]
        let folded = SidebarBuckets.foldedKeys(candidates) { finished.contains($0.payload) }
        // Only a finished row that lists under its parent folds. One level
        // only, as families list, and a row whose parent has no row stays.
        #expect(folded == [key("Merged A"), key("Merged B")])

        let layout = SidebarBuckets.layout(candidates, pin: nil)
        let items = SidebarBuckets.items(layout.entries(.needsYou), folded: folded).map { item in
            switch item {
            case .row(let entry): names([entry])[0]
            case .finishedChildren(let parent, let rows):
                "fold under \(parent == key("Parent") ? "Parent" : "?"): " + rows.map(\.payload).joined(separator: ", ")
            }
        }
        #expect(items == ["Parent", "  Open child (dimmed)", "fold under Parent: Merged A, Merged B"])
        let idle = SidebarBuckets.items(layout.entries(.idle), folded: folded).map { item -> String in
            guard case .row(let entry) = item else { return "fold" }
            return entry.payload
        }
        #expect(idle == ["Grandchild merged", "Lone merged", "Orphan merged"])
    }

    @Test func onlyFamiliesWithNothingOpenLeaveTheBuckets() {
        let candidates = [
            row("Open parent", .needsYou),
            row("Merged under open parent", .idle, parent: "Open parent"),
            row("Merged parent", .idle),
            row("Merged child", .idle, parent: "Merged parent"),
            row("Merged parent, open child", .idle),
            row("Open child", .running, parent: "Merged parent, open child"),
            row("Lone merged", .idle),
            row("Orphan merged", .idle, parent: "Closed parent"),
            row("Merged grandchild", .idle, parent: "Merged under open parent"),
            row("Lone open", .idle),
        ]
        let finished: Set = [
            "Merged under open parent", "Merged parent", "Merged child", "Merged parent, open child",
            "Lone merged", "Orphan merged", "Merged grandchild",
        ]
        let leaving = SidebarBuckets.finishedFamilyKeys(candidates) { finished.contains($0.payload) }
        // A family leaves only when all of it is finished. A finished row
        // in a family with an open row stays: under an open parent it
        // folds, and a finished parent keeps its open child company. A row
        // whose parent has no row, or lists under another task, is a family
        // of its own, as families list.
        #expect(leaving == Set(["Merged parent", "Merged child", "Lone merged", "Orphan merged", "Merged grandchild"].map(key)))
        #expect(SidebarBuckets.foldedKeys(candidates) { finished.contains($0.payload) }.contains(key("Merged under open parent")))
        // The selected row's family stays while the row is pinned, so a
        // task that merges while the user looks at it does not move.
        let keepingChild = SidebarBuckets.finishedFamilyKeys(candidates, keeping: key("Merged child")) { finished.contains($0.payload) }
        #expect(keepingChild == Set(["Lone merged", "Orphan merged", "Merged grandchild"].map(key)))
    }

    @Test func theSelectedRowHoldsWhileItsTurnIsReadAndMovesWhenWorkResumes() {
        var candidates = [row("Thumbnail", .needsYou), row("Hostname", .needsYou), row("Deploy", .running)]
        var layout = SidebarBuckets.layout(candidates, pin: nil)
        #expect(names(layout.entries(.needsYou)) == ["Thumbnail", "Hostname"])

        // Selecting the row reads it: it holds in Needs you, dimmed.
        var pin = SidebarBuckets.pin(previous: nil, selected: key("Thumbnail"), displayed: layout.displayed)
        candidates[0] = row("Thumbnail", .idle)
        layout = SidebarBuckets.layout(candidates, pin: pin)
        #expect(names(layout.entries(.needsYou)) == ["Thumbnail (dimmed)", "Hostname"])
        #expect(layout.entries(.idle).isEmpty)

        // Work resuming moves it to Running at once, in its place.
        pin = SidebarBuckets.pin(previous: layout.pin, selected: key("Thumbnail"), displayed: layout.displayed)
        candidates[0] = row("Thumbnail", .running)
        layout = SidebarBuckets.layout(candidates, pin: pin)
        #expect(names(layout.entries(.running)) == ["Thumbnail", "Deploy"])

        // Back at the prompt while still selected: it holds in Running.
        pin = SidebarBuckets.pin(previous: layout.pin, selected: key("Thumbnail"), displayed: layout.displayed)
        candidates[0] = row("Thumbnail", .idle)
        layout = SidebarBuckets.layout(candidates, pin: pin)
        #expect(names(layout.entries(.running)) == ["Thumbnail (dimmed)", "Deploy"])

        // Another selection releases it to Idle.
        pin = SidebarBuckets.pin(previous: layout.pin, selected: key("Hostname"), displayed: layout.displayed)
        layout = SidebarBuckets.layout(candidates, pin: pin)
        #expect(names(layout.entries(.idle)) == ["Thumbnail"])
    }

    @Test func aHeldRowStillMovesToAMoreUrgentBucket() {
        var candidates = [row("Deploy", .idle), row("Other", .idle)]
        var layout = SidebarBuckets.layout(candidates, pin: nil)
        let pin = SidebarBuckets.pin(previous: nil, selected: key("Deploy"), displayed: layout.displayed)
        candidates[0] = row("Deploy", .needsYou)
        layout = SidebarBuckets.layout(candidates, pin: pin)
        #expect(names(layout.entries(.needsYou)) == ["Deploy"])
        #expect(layout.pin == SidebarBucketPin(key: key("Deploy"), bucket: .needsYou))
    }

    @Test func aSelectedParentFollowsItsFamilyWhileItWorks() {
        var candidates = [row("Parent", .needsYou), row("Child", .needsYou, parent: "Parent")]
        var layout = SidebarBuckets.layout(candidates, pin: nil)
        var pin = SidebarBuckets.pin(previous: nil, selected: key("Parent"), displayed: layout.displayed)

        // The selected parent starts work; its child still needs the user.
        candidates[0] = row("Parent", .running)
        layout = SidebarBuckets.layout(candidates, pin: pin)
        #expect(names(layout.entries(.needsYou)) == ["Parent (dimmed)", "  Child"])

        // The child calms while the parent stays selected: the family moves
        // to Running with the working parent.
        pin = SidebarBuckets.pin(previous: layout.pin, selected: key("Parent"), displayed: layout.displayed)
        candidates[1] = row("Child", .idle, parent: "Parent")
        layout = SidebarBuckets.layout(candidates, pin: pin)
        #expect(names(layout.entries(.running)) == ["Parent", "  Child (dimmed)"])
        #expect(layout.entries(.needsYou).isEmpty)
    }

    @Test func needsYouListsOnlyRowsThatNeedTheUser() {
        let candidates = [
            row("Calm parent", .running),
            row("Asking child", .needsYou, parent: "Calm parent"),
            row("Asking parent", .needsYou),
            row("Asking child 2", .needsYou, parent: "Asking parent"),
            row("Idle child", .idle, parent: "Asking parent"),
            row("Child of another project", .needsYou, parent: "Elsewhere"),
            row("Idle", .idle),
        ]
        let list = SidebarBuckets.needsYou(candidates, pin: nil)
        // A child lists under its parent, which repeats as a grouping row
        // when its own state does not list it. Only a child whose parent
        // is not on the card names it with ↖.
        #expect(names(list.entries(.needsYou)) == [
            "Calm parent (parent)", "  Asking child", "Asking parent", "  Asking child 2", "Child of another project ↖",
        ])
        #expect(list.displayed[key("Calm parent")] == nil)
        #expect(list.entries(.readyToReview).isEmpty)
    }

    @Test func needsYouListsReviewsInASectionOfTheirOwn() {
        let candidates = [
            row("Asks", .needsYou),
            row("Pull request", .readyToReview),
            row("Review parent", .readyToReview),
            row("Asking child", .needsYou, parent: "Review parent"),
            row("Review child", .readyToReview, parent: "Running parent"),
            row("Running parent", .running),
            row("Idle", .idle),
        ]
        let list = SidebarBuckets.needsYou(candidates, pin: nil)
        // Each row lists in its own bucket. A parent that waits for review
        // lists there at full strength, and repeats as a grouping row above
        // its asking child.
        #expect(names(list.entries(.needsYou)) == ["Asks", "Review parent (parent)", "  Asking child"])
        #expect(names(list.entries(.readyToReview)) == [
            "Pull request", "Review parent", "Running parent (parent)", "  Review child",
        ])
        #expect(list.entries(.running).isEmpty && list.entries(.idle).isEmpty)
        #expect(SidebarBuckets.counts(candidates)[.readyToReview] == 3)

        // In All, a running parent lists with its child that waits for
        // review, as with a child that asks.
        let layout = SidebarBuckets.layout(candidates, pin: nil)
        #expect(names(layout.entries(.readyToReview)) == ["Pull request", "Running parent (dimmed)", "  Review child"])
        #expect(layout.entries(.running).isEmpty)
    }

    @Test func aSelectedReviewHoldsInItsSectionWhileItsTaskCalmsDown() {
        var candidates = [row("Review", .readyToReview), row("Asks", .needsYou)]
        var list = SidebarBuckets.needsYou(candidates, pin: nil)
        var pin = SidebarBuckets.pin(previous: nil, selected: key("Review"), displayed: list.displayed)

        // The user accepts the work by hand, so the task goes idle.
        candidates[0] = row("Review", .idle)
        list = SidebarBuckets.needsYou(candidates, pin: pin)
        #expect(names(list.entries(.readyToReview)) == ["Review (dimmed)"])

        // A question while selected moves it up at once.
        pin = SidebarBuckets.pin(previous: list.pin, selected: key("Review"), displayed: list.displayed)
        candidates[0] = row("Review", .needsYou)
        list = SidebarBuckets.needsYou(candidates, pin: pin)
        #expect(names(list.entries(.needsYou)) == ["Review", "Asks"])
        #expect(list.entries(.readyToReview).isEmpty)
    }

    @Test func needsYouHoldsTheSelectedRowUntilTheSelectionMovesOrWorkResumes() {
        var candidates = [row("Thumbnail", .needsYou), row("Hostname", .needsYou)]
        var list = SidebarBuckets.needsYou(candidates, pin: nil)
        var pin = SidebarBuckets.pin(previous: nil, selected: key("Thumbnail"), displayed: list.displayed)

        candidates[0] = row("Thumbnail", .idle)
        list = SidebarBuckets.needsYou(candidates, pin: pin)
        #expect(names(list.entries(.needsYou)) == ["Thumbnail (dimmed)", "Hostname"])

        // Selecting another row lets it go.
        pin = SidebarBuckets.pin(previous: list.pin, selected: key("Hostname"), displayed: list.displayed)
        list = SidebarBuckets.needsYou(candidates, pin: pin)
        #expect(names(list.entries(.needsYou)) == ["Hostname"])

        // A held row that starts work leaves at once.
        candidates = [row("Thumbnail", .needsYou), row("Hostname", .needsYou)]
        list = SidebarBuckets.needsYou(candidates, pin: nil)
        pin = SidebarBuckets.pin(previous: nil, selected: key("Thumbnail"), displayed: list.displayed)
        candidates[0] = row("Thumbnail", .running)
        list = SidebarBuckets.needsYou(candidates, pin: pin)
        #expect(names(list.entries(.needsYou)) == ["Hostname"])
    }

    /// The case that made parents come and go: a parent's own state
    /// changes while its children wait. The children stay in their own
    /// buckets under the parent, and only the parent's row changes.
    @Test func needsYouKeepsChildrenInPlaceWhileTheirParentChanges() {
        var candidates = [
            row("Parent", .running),
            row("Asks", .needsYou, parent: "Parent"),
            row("Pull request", .readyToReview, parent: "Parent"),
            row("Works", .running, parent: "Parent"),
        ]
        var list = SidebarBuckets.needsYou(candidates, pin: nil)
        #expect(names(list.entries(.needsYou)) == ["Parent (parent)", "  Asks"])
        #expect(names(list.entries(.readyToReview)) == ["Parent (parent)", "  Pull request"])
        #expect(SidebarBuckets.counts(candidates) == [.needsYou: 1, .readyToReview: 1, .running: 2])

        // The parent finishes a turn the user has not read.
        candidates[0] = row("Parent", .needsYou)
        list = SidebarBuckets.needsYou(candidates, pin: nil)
        #expect(names(list.entries(.needsYou)) == ["Parent", "  Asks"])
        #expect(names(list.entries(.readyToReview)) == ["Parent (parent)", "  Pull request"])

        // The user selects the parent and reads it: it holds its place
        // while selected, then turns back into a grouping row.
        let pin = SidebarBuckets.pin(previous: nil, selected: key("Parent"), displayed: list.displayed)
        candidates[0] = row("Parent", .idle)
        list = SidebarBuckets.needsYou(candidates, pin: pin)
        #expect(names(list.entries(.needsYou)) == ["Parent (dimmed)", "  Asks"])
        #expect(names(list.entries(.readyToReview)) == ["Parent (parent)", "  Pull request"])
        list = SidebarBuckets.needsYou(candidates, pin: nil)
        #expect(names(list.entries(.needsYou)) == ["Parent (parent)", "  Asks"])

        // The asking child starts work: the parent leaves Needs you with it.
        candidates[1] = row("Asks", .running, parent: "Parent")
        list = SidebarBuckets.needsYou(candidates, pin: nil)
        #expect(list.entries(.needsYou).isEmpty)
        #expect(names(list.entries(.readyToReview)) == ["Parent (parent)", "  Pull request"])
    }

    /// One level only. A grandchild lists under its parent where the
    /// parent can group it, and alone, naming the parent, where the parent
    /// lists under a task of its own.
    @Test func needsYouGroupsAGrandchildOnlyWhereItsParentIsARoot() {
        var candidates = [
            row("Grandparent", .running),
            row("Parent", .readyToReview, parent: "Grandparent"),
            row("Grandchild", .needsYou, parent: "Parent"),
        ]
        var list = SidebarBuckets.needsYou(candidates, pin: nil)
        #expect(names(list.entries(.needsYou)) == ["Parent (parent) ↖", "  Grandchild"])
        #expect(names(list.entries(.readyToReview)) == ["Grandparent (parent)", "  Parent"])

        // A sibling that asks brings the grandparent into Needs you, so the
        // parent lands under it and cannot group the grandchild.
        candidates.append(row("Sibling asks", .needsYou, parent: "Grandparent"))
        list = SidebarBuckets.needsYou(candidates, pin: nil)
        #expect(names(list.entries(.needsYou)) == ["Grandparent (parent)", "  Sibling asks", "Grandchild ↖"])
        #expect(names(list.entries(.readyToReview)) == ["Grandparent (parent)", "  Parent"])
    }
}
