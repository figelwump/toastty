import CoreState
import Foundation
import RemoteProtocol
import Testing

struct TaskWebhookEventDetectorTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let task = UUID()

    private func state(
        _ group: String, _ attention: String? = nil, merged: Bool = false, stop: Int = 0, alerts: [TaskAlert] = [],
        title: String = "Fix it", critical: TaskCritical? = nil
    ) -> TaskWebhookTaskState {
        TaskWebhookTaskState(
            key: .init(group: group, attention: attention, merged: merged, stop: stop, alerts: alerts, critical: critical),
            title: title, projectRoot: "/repo"
        )
    }

    private func outage(_ service: String = "api.example.com") -> TaskCritical {
        TaskCritical(reason: .productionDown, service: service, since: t0)
    }

    private func primed(_ initial: TaskWebhookTaskState) -> TaskWebhookEventDetector {
        var detector = TaskWebhookEventDetector()
        _ = detector.observe([task: initial], now: t0)
        return detector
    }

    @Test func firstObservationOnlyRecords() {
        var detector = TaskWebhookEventDetector()
        #expect(detector.observe([task: state("needsYou", "awaitingReply")], now: t0).isEmpty)
        #expect(detector.isPrimed)
    }

    @Test func agentStageCountsOnlyAfterItHoldsForTheSettleWindow() {
        var detector = primed(state("running"))
        let waiting = state("needsYou", "awaitingReply")
        #expect(detector.observe([task: waiting], now: t0.addingTimeInterval(1)).isEmpty)
        #expect(detector.observe([task: waiting], now: t0.addingTimeInterval(3)).isEmpty)
        let changes = detector.observe([task: waiting], now: t0.addingTimeInterval(4))
        #expect(changes.map(\.events) == [[.needsYou]])
        #expect(changes.first?.state.key.attention == "awaitingReply")
        // It fires once.
        #expect(detector.observe([task: waiting], now: t0.addingTimeInterval(10)).isEmpty)
    }

    @Test func aStatusThatFlickersBackSendsNothing() {
        var detector = primed(state("needsYou", "agentFinished"))
        #expect(detector.observe([task: state("running")], now: t0.addingTimeInterval(1)).isEmpty)
        #expect(detector.observe([task: state("needsYou", "agentFinished")], now: t0.addingTimeInterval(2)).isEmpty)
        #expect(detector.observe([task: state("needsYou", "agentFinished")], now: t0.addingTimeInterval(9)).isEmpty)
    }

    @Test func aNewReasonInsideNeedsYouFiresAgain() {
        var detector = primed(state("needsYou", "agentFinished"))
        _ = detector.observe([task: state("needsYou", "awaitingReply")], now: t0.addingTimeInterval(1))
        let changes = detector.observe([task: state("needsYou", "awaitingReply")], now: t0.addingTimeInterval(5))
        #expect(changes.map(\.events) == [[.needsYou]])
    }

    @Test func addingIdentityToAnExistingQuestionDoesNotReportANewQuestion() {
        var waiting = state("needsYou", "awaitingReply")
        waiting.question = "Which check should run next?"
        var detector = primed(waiting)
        waiting.key.questionIdentity = "original-question"
        #expect(detector.observe([task: waiting], now: t0.addingTimeInterval(1), settleInterval: 0).isEmpty)

        // Once the question has an identity, replacing it counts even if
        // the text is the same.
        waiting.key.questionIdentity = "new-question"
        let changes = detector.observe([task: waiting], now: t0.addingTimeInterval(2), settleInterval: 0)
        #expect(changes.first?.state.key.questionIdentity == "new-question")
    }

    @Test func runningAndIdleAreReportedForWebhooksThatOptIn() {
        var detector = primed(state("needsYou", "agentFinished"))
        _ = detector.observe([task: state("running")], now: t0.addingTimeInterval(1))
        #expect(detector.observe([task: state("running")], now: t0.addingTimeInterval(5)).map(\.events) == [[.running]])
        _ = detector.observe([task: state("idle")], now: t0.addingTimeInterval(6))
        #expect(detector.observe([task: state("idle")], now: t0.addingTimeInterval(10)).map(\.events) == [[.idle]])
    }

    @Test func recordStagesAndMergesCountAtOnce() {
        var detector = primed(state("needsYou", "review"))
        let merged = detector.observe([task: state("toShip", merged: true)], now: t0.addingTimeInterval(1))
        #expect(merged.map(\.events) == [[.merged, .done]])
        // To ship then Done is still done: the change counts, with no
        // second event.
        let shipped = detector.observe([task: state("done", merged: true)], now: t0.addingTimeInterval(2))
        #expect(shipped.map(\.events) == [[]])
        #expect(shipped.first?.state.key.group == "done")
        #expect(detector.observe([task: state("archived", merged: true)], now: t0.addingTimeInterval(3)).map(\.events) == [[.archived]])
    }

    @Test func aDeletedTaskReportsItsLastState() {
        var detector = primed(state("needsYou", "review", title: "Ship webhooks"))
        let changes = detector.observe([:], now: t0.addingTimeInterval(1))
        #expect(changes.map(\.events) == [[.deleted]])
        #expect(changes.first?.state.title == "Ship webhooks")
    }

    @Test func aNewTaskThatNeedsTheUserFiresAtOnce() {
        var detector = primed(state("running"))
        let other = UUID()
        let changes = detector.observe([task: state("running"), other: state("needsYou", "pickWorkspace")], now: t0.addingTimeInterval(1))
        #expect(changes.map(\.taskID) == [other])
        #expect(changes.map(\.events) == [[.needsYou]])
    }

    @Test func theCriticalLevelFiresAtOnceWhenItStartsAndWhenItClears() {
        var detector = primed(state("running"))
        // The record decides the level: no settle window.
        let on = detector.observe([task: state("running", critical: outage())], now: t0.addingTimeInterval(1))
        #expect(on.map(\.events) == [[.critical]])
        #expect(on.first?.state.key.critical == outage())
        #expect(detector.observe([task: state("running", critical: outage())], now: t0.addingTimeInterval(9)).isEmpty)

        // The task asks while it is critical: the stage settles as always,
        // and its event carries the level.
        _ = detector.observe([task: state("needsYou", "awaitingReply", critical: outage())], now: t0.addingTimeInterval(10))
        let asks = detector.observe([task: state("needsYou", "awaitingReply", critical: outage())], now: t0.addingTimeInterval(13))
        #expect(asks.map(\.events) == [[.needsYou]])
        #expect(asks.first?.state.key.critical == outage())

        // Another outage fires again; the same one set again does not.
        let other = detector.observe([task: state("needsYou", "awaitingReply", critical: outage("db.example.com"))], now: t0.addingTimeInterval(14))
        #expect(other.map(\.events) == [[.critical]])

        // It clears at once, with no level in the state.
        let off = detector.observe([task: state("needsYou", "awaitingReply")], now: t0.addingTimeInterval(15))
        #expect(off.map(\.events) == [[.critical]])
        #expect(off.first?.state.key.critical == nil)

        // Done clears the mark: both events, the level's first.
        _ = detector.observe([task: state("running", critical: outage())], now: t0.addingTimeInterval(16))
        #expect(detector.observe([task: state("done")], now: t0.addingTimeInterval(17)).map(\.events) == [[.critical, .done]])
    }

    @Test func aCriticalChangeNeitherHurriesNorDelaysAStageThatSettles() {
        var detector = primed(state("running"))
        _ = detector.observe([task: state("needsYou", "awaitingReply")], now: t0.addingTimeInterval(1))
        // The level counts at once, with the stage that counted before.
        let on = detector.observe([task: state("needsYou", "awaitingReply", critical: outage())], now: t0.addingTimeInterval(2))
        #expect(on.map(\.events) == [[.critical]])
        #expect(on.first?.state.key.group == "running")
        // The stage still counts from its own start.
        let asks = detector.observe([task: state("needsYou", "awaitingReply", critical: outage())], now: t0.addingTimeInterval(4))
        #expect(asks.map(\.events) == [[.needsYou]])
        #expect(asks.first?.state.key.critical == outage())
    }

    // MARK: - A retry that fails again

    /// A setup that failed for the `stop`th time.
    private func failed(_ stop: Int, title: String = "Fix it") -> TaskWebhookTaskState {
        state("needsYou", "setupFailed", stop: stop, title: title)
    }

    /// Feeds one state a second, as the app samples them, from `start`
    /// seconds on. Returns the events with the second each one counted.
    private func run(
        _ detector: inout TaskWebhookEventDetector, from start: Int = 1, _ states: [TaskWebhookTaskState]
    ) -> [String] {
        states.enumerated().flatMap { offset, state in
            detector.observe([task: state], now: t0.addingTimeInterval(TimeInterval(start + offset)))
                .flatMap { change in change.events.map { "\($0.rawValue)@\(start + offset)" } }
        }
    }

    private func relaunched(_ detector: TaskWebhookEventDetector) throws -> TaskWebhookEventDetector {
        try JSONDecoder().decode(TaskWebhookEventDetector.self, from: JSONEncoder().encode(detector))
    }

    @Test func aRetryThatFailsAtOnceFiresOnce() {
        let again = Array(repeating: failed(2), count: 8)
        var seenStarting = primed(failed(1))
        #expect(run(&seenStarting, [state("running")] + again) == ["needs_you@5"])
        // The whole retry fits between two samples.
        var unseen = primed(failed(1))
        #expect(run(&unseen, again) == ["needs_you@4"])
    }

    @Test func aStopThatOnlyPassesThroughAnotherStageFiresNothing() {
        var detector = primed(failed(1))
        #expect(run(&detector, [state("running"), state("running")] + Array(repeating: failed(1), count: 8)) == [])
    }

    @Test func twoRetriesInARowFireOnceWhenTheFirstFailureDidNotSettle() {
        var quick = primed(failed(1))
        #expect(run(&quick, [failed(2), state("running")] + Array(repeating: failed(3), count: 8)) == ["needs_you@6"])
        var slow = primed(failed(1))
        #expect(run(&slow, Array(repeating: failed(2), count: 5) + Array(repeating: failed(3), count: 5)) == ["needs_you@4", "needs_you@9"])
    }

    @Test func aRetryThatRunsLongerThanTheSettleTimeFiresAsBefore() {
        let running = Array(repeating: state("running"), count: 5)
        var fails = primed(failed(1))
        #expect(run(&fails, running + Array(repeating: failed(2), count: 8)) == ["running@4", "needs_you@9"])
        var succeeds = primed(failed(1))
        #expect(run(&succeeds, running + running) == ["running@4"])
    }

    @Test func aFailureAfterARetrySurvivesAQuit() throws {
        // Quit while the new failure settles: it counts after the relaunch.
        var settling = primed(failed(1))
        #expect(run(&settling, [state("running"), failed(2)]) == [])
        var restored = try relaunched(settling)
        #expect(run(&restored, from: 60, Array(repeating: failed(2), count: 5)) == ["needs_you@60"])
        // Told once, also after the next relaunch.
        restored = try relaunched(restored)
        #expect(run(&restored, from: 90, Array(repeating: failed(2), count: 5)) == [])

        // Quit between the retry and its failure, which the relaunch records.
        var retrying = primed(failed(1))
        #expect(run(&retrying, [state("running")]) == [])
        restored = try relaunched(retrying)
        #expect(run(&restored, from: 60, Array(repeating: failed(2), count: 5)) == ["needs_you@63"])
    }

    @Test func aBaselineFromABuildThatDidNotCountStopsFiresOnlyForANewStop() throws {
        let saved = try JSONEncoder().encode(primed(failed(0)))
        let earlier = try #require(String(data: saved, encoding: .utf8)).replacingOccurrences(of: #""stop""#, with: #""other""#)
        #expect(earlier.contains("other"))
        var restored = try JSONDecoder().decode(TaskWebhookEventDetector.self, from: Data(earlier.utf8))
        #expect(run(&restored, Array(repeating: failed(0), count: 5)) == [])
        #expect(run(&restored, from: 10, Array(repeating: failed(1), count: 5)) == ["needs_you@13"])
    }

    /// Two agents failed and the later one closed: the older failure is left,
    /// which was told before.
    @Test func anOlderStopFiresNothingAndKeepsThePayloadCurrent() {
        var detector = primed(failed(5))
        #expect(run(&detector, Array(repeating: failed(3, title: "Renamed"), count: 5)) == [])
        #expect(detector.baseline?[task]?.title == "Renamed")
        #expect(run(&detector, from: 10, Array(repeating: failed(6), count: 5)) == ["needs_you@13"])
    }

    @Test func anAlertThatCountsFirstDoesNotHideTheNewStop() {
        var detector = primed(failed(1))
        _ = detector.observe([task: state("needsYou", "setupFailed", stop: 1, alerts: [.silent])], now: t0.addingTimeInterval(1))
        let again = state("needsYou", "setupFailed", stop: 2, alerts: [.silent])
        _ = detector.observe([task: again], now: t0.addingTimeInterval(3))
        let alert = detector.observe([task: again], now: t0.addingTimeInterval(4))
        #expect(alert.map(\.events) == [[]])
        #expect(detector.observe([task: again], now: t0.addingTimeInterval(6)).map(\.events) == [[.needsYou]])
    }

    @Test func aSavedBaselineSurvivesARelaunch() throws {
        var detector = primed(state("needsYou", "review"))
        let data = try JSONEncoder().encode(detector)
        var restored = try JSONDecoder().decode(TaskWebhookEventDetector.self, from: data)
        // Still waiting: nothing new.
        #expect(restored.observe([task: state("needsYou", "review")], now: t0.addingTimeInterval(60)).isEmpty)
        // Merged while Toastty was quit: fires once.
        #expect(restored.observe([task: state("done", merged: true)], now: t0.addingTimeInterval(61)).map(\.events) == [[.merged, .done]])
        detector.reset()
        #expect(detector.observe([task: state("done", merged: true)], now: t0).isEmpty)
    }
}

struct TaskWebhookSettingsTests {
    private func webhook(_ change: (inout TaskWebhook) -> Void = { _ in }) -> TaskWebhook {
        var webhook = TaskWebhook(
            name: "grok",
            url: "https://hooks.example.com/v1/routines/rt_8f2c91ab77/wake",
            auth: .bearer,
            requestedAt: Date(timeIntervalSince1970: 0),
            requestedBy: TaskWebhookRequester()
        )
        change(&webhook)
        return webhook
    }

    @Test func theApprovalDigestCoversWhereAndWhatButNotState() {
        let base = webhook().settingsDigest
        #expect(webhook { $0.url = "https://evil.example.com/x" }.settingsDigest != base)
        #expect(webhook { $0.events = [.needsYou] }.settingsDigest != base)
        #expect(webhook { $0.roots = ["/repo"] }.settingsDigest != base)
        #expect(webhook { $0.externalRefPrefix = "grok:" }.settingsDigest != base)
        #expect(webhook { $0.auth = .hmac }.settingsDigest != base)
        #expect(webhook { $0.status = .approved; $0.lastDelivery = TaskWebhookDelivery(at: Date(), statusCode: 200) }.settingsDigest == base)
        // Field boundaries hold whatever the values contain.
        #expect(webhook { $0.roots = ["/a\u{1F}/b"] }.settingsDigest != webhook { $0.roots = ["/a", "/b"] }.settingsDigest)
    }

    @Test func filtersMatchRootsAndExternalReferences() {
        let all = webhook()
        #expect(all.matches(projectRoot: nil, externalRefID: nil))
        let scoped = webhook { $0.roots = ["/repos/toastty"]; $0.externalRefPrefix = "grok:" }
        #expect(scoped.matches(projectRoot: "/repos/toastty", externalRefID: "grok:12"))
        #expect(scoped.matches(projectRoot: "/repos/toastty/sub", externalRefID: "grok:12"))
        #expect(scoped.matches(projectRoot: "/repos/toastty-other", externalRefID: "grok:12") == false)
        #expect(scoped.matches(projectRoot: "/repos/toastty", externalRefID: nil) == false)
        #expect(scoped.matches(projectRoot: "/repos/toastty", externalRefID: "linear:1") == false)
    }

    @Test func theDisplayURLKeepsTheHostAndHidesThePath() {
        #expect(webhook().displayURL == "https://hooks.example.com/…")
        #expect(TaskWebhookValidation.displayURL("https://h.example/abc123?token=x") == "https://h.example/…")
        #expect(TaskWebhookValidation.displayURL("http://127.0.0.1:8080") == "http://127.0.0.1:8080")
    }

    @Test func urlsMustBeHTTPSExceptLoopback() throws {
        #expect(try TaskWebhookValidation.validateURL(" https://a.example/x ") == "https://a.example/x")
        #expect(try TaskWebhookValidation.validateURL("http://127.0.0.1:8080/x") == "http://127.0.0.1:8080/x")
        #expect(try TaskWebhookValidation.validateURL("http://localhost/x") == "http://localhost/x")
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateURL("http://a.example/x") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateURL("https://user:pw@a.example/x") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateURL("ftp://a.example/x") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateURL("a.example/x") }
    }

    @Test func authModesParseAndHeaderNamesAreChecked() throws {
        #expect(TaskWebhookAuth("bearer") == .bearer)
        #expect(TaskWebhookAuth("header:X-Sender-Key") == .header(name: "X-Sender-Key"))
        #expect(TaskWebhookAuth("hmac") == .hmac)
        #expect(TaskWebhookAuth("header:") == nil)
        #expect(TaskWebhookAuth("basic") == nil)
        try TaskWebhookValidation.validateAuth(.header(name: "X-Sender-Key"), url: "https://a.example")
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateAuth(.header(name: "Host"), url: "https://a.example") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateAuth(.header(name: "Toastty-Event-ID"), url: "https://a.example") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateAuth(.header(name: "X Bad"), url: "https://a.example") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateAuth(.none, url: "https://a.example") }
        try TaskWebhookValidation.validateAuth(.none, url: "http://127.0.0.1:9/x")
    }

    @Test func secretsAndNamesAreChecked() throws {
        try TaskWebhookValidation.validateSecret("0123456789abcdef")
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateSecret("short") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateSecret("0123456789abcdef with space") }
        try TaskWebhookValidation.validateName("grok-bot_2")
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateName("Grok") }
        #expect(throws: TaskWebhookValidationError.self) { try TaskWebhookValidation.validateName("-x") }
    }

    @Test func theSignatureMatchesAnHMACOfTimestampAndBody() {
        let header = TaskWebhookSignature.header(secret: "0123456789abcdef-secret", timestamp: 1_800_000_000, body: Data(#"{"a":1}"#.utf8))
        #expect(header == "t=1800000000,v1=a95fb1cc54a8da42527df108b59e48635de2e4b67017c98aa3ced6c359aba57a")
    }

    @Test func retriesBackOffAndRefusalsStop() {
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: 204) == .delivered)
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: nil) == .retry)
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: 503) == .retry)
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: 429) == .retry)
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: 401) == .disable(reason: "HTTP 401"))
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: 410) == .disable(reason: "HTTP 410"))
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: 400) == .drop)
        #expect(TaskWebhookRetryPolicy.outcome(statusCode: 302) == .drop)
        #expect([1, 2, 3, 6, 20].map(TaskWebhookRetryPolicy.delay(afterAttempts:)) == [5, 15, 45, 600, 600])
    }

    @Test func thePayloadKeepsNullKeysAndCarriesNoReplyText() throws {
        let state = TaskWebhookTaskState(
            key: .init(group: "needsYou", attention: "awaitingReply"),
            title: "Webhook design",
            question: "Approve the design?"
        )
        let payload = TaskWebhookPayload(
            eventID: UUID(), type: .needsYou, occurredAt: Date(timeIntervalSince1970: 1_800_000_000),
            webhook: "grok", taskID: UUID(), state: state
        )
        let object = try JSONSerialization.jsonObject(with: try payload.encoded()) as? [String: Any]
        #expect(object?["type"] as? String == "task.needs_you")
        #expect(object?["occurredAt"] as? String == "2027-01-15T08:00:00Z")
        let task = object?["task"] as? [String: Any]
        #expect(task?["question"] as? String == "Approve the design?")
        #expect(task?.keys.contains("mergedAt") == true)
        #expect(task?["mergedAt"] is NSNull)
        #expect(task?["critical"] is NSNull)
        #expect(Set(task?.keys ?? [:].keys)
            == ["id", "title", "projectRoot", "externalRef", "stage", "question", "pullRequestURL", "mergedAt", "critical"])
    }

    @Test func everyEventOfACriticalTaskCarriesTheLevelNextToTheStage() throws {
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let state = TaskWebhookTaskState(
            key: .init(
                group: "needsYou", attention: "awaitingReply",
                critical: TaskCritical(reason: .productionDown, service: "api.example.com", since: since)
            ),
            title: "Update the Computer",
            question: "Roll back to 0.10.2?"
        )
        for type in [TaskWebhookEventType.needsYou, .critical] {
            let payload = TaskWebhookPayload(
                eventID: UUID(), type: type, occurredAt: since, webhook: "grok", taskID: UUID(), state: state
            )
            let object = try JSONSerialization.jsonObject(with: try payload.encoded()) as? [String: Any]
            #expect(object?["type"] as? String == type.payloadType)
            let task = object?["task"] as? [String: Any]
            #expect(task?["stage"] as? [String: String] == ["group": "needsYou", "attention": "awaitingReply"])
            #expect(task?["critical"] as? [String: String] == [
                "reason": "productionDown", "service": "api.example.com", "since": "2027-01-15T08:00:00Z",
            ])
        }
        #expect(TaskWebhookEventType.critical.payloadType == "task.critical")
    }

    @Test func criticalEventsAreAnOptInKeptApartFromTheTaskEvents() throws {
        let base = webhook()
        #expect(base.receives(.needsYou))
        #expect(base.receives(.critical) == false)
        let critical = webhook { $0.criticalEvents = true }
        #expect(critical.receives(.critical))
        // Approval covers it: adding it needs the user's approval again.
        #expect(critical.settingsDigest != base.settingsDigest)
        #expect(critical.eventNames == ["needs_you", "merged", "done", "archived", "deleted", "critical"])
        #expect(critical.eventTitles.last == "Critical")
        // The saved webhook keeps it out of `events`, so a build that does
        // not know the event still reads the file; a webhook saved before
        // it has none.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(critical)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["events"] as? [String] == ["needs_you", "merged", "done", "archived", "deleted"])
        #expect(object["criticalEvents"] as? Bool == true)
        var older = object
        older["criticalEvents"] = nil
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(TaskWebhook.self, from: try JSONSerialization.data(withJSONObject: older))
        #expect(decoded.criticalEvents == false)
        #expect(decoded.settingsDigest == base.settingsDigest)
    }
}
