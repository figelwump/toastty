import CryptoKit
import Foundation
import RemoteProtocol

/// What a webhook event says about a task. The stage fields decide which
/// events fire; the rest goes into the payload, and is kept so a deleted
/// task can still be described.
public struct TaskWebhookTaskState: Codable, Equatable, Sendable {
    public struct Key: Codable, Equatable, Sendable {
        /// `TaskStage.Group`'s name: needsYou, running, idle, toShip, done,
        /// archived.
        public var group: String
        /// Why the task needs the user, inside needsYou.
        public var attention: String?
        /// The identity of the open question while the task awaits a reply.
        /// A replacement question can wake the coordinator at the same stage.
        public var questionIdentity: String?
        public var merged: Bool
        /// Which stop this is, inside an attention that a retry can return
        /// to: a setup, a move, a cleanup or an agent's turn that failed. It
        /// only grows, so a higher number is a new attempt that failed, and
        /// counts as a change also when the stage looks the same. 0 for
        /// every other stage.
        public var stop: Int
        /// The task's alerts for the coordinator, in `TaskAlert.allCases`
        /// order. No webhook event reads them: `events(from:to:)` looks at
        /// the stage only, and the payload does not carry them.
        public var alerts: [TaskAlert]
        /// The task's critical level (`TaskCritical`). The record decides
        /// it, so a change counts at once, and it fires the `critical`
        /// event. Every event's payload carries it.
        public var critical: TaskCritical?

        public init(
            group: String, attention: String? = nil, merged: Bool = false, stop: Int = 0, alerts: [TaskAlert] = [],
            critical: TaskCritical? = nil, questionIdentity: String? = nil
        ) {
            self.group = group
            self.attention = attention
            self.merged = merged
            self.stop = stop
            self.alerts = alerts
            self.critical = critical
            self.questionIdentity = questionIdentity
        }

        /// The same stage and the same stop, whatever the alerts.
        func hasSameStage(as other: Key) -> Bool {
            group == other.group && attention == other.attention && merged == other.merged && stop == other.stop
                && questionIdentity == other.questionIdentity
        }

        /// Takes the stage of `other`, and keeps the alerts and the critical
        /// level.
        mutating func setStage(from other: Key) {
            group = other.group
            attention = other.attention
            merged = other.merged
            stop = other.stop
            questionIdentity = other.questionIdentity
        }

        /// A stage the record decides, not the live agent: it cannot
        /// flicker, so it skips the settle window.
        var isSettledByRecord: Bool {
            ["done", "toShip", "archived"].contains(group)
        }
    }

    public var key: Key
    public var title: String
    public var projectRoot: String?
    public var externalRef: TaskExternalRef?
    public var question: String?
    public var pullRequestURL: String?
    public var mergedAt: Date?
    /// The user asked for a release right after the task merges, so its
    /// merge wakes the coordinator. Not in the webhook payload.
    public var releaseAfterMerge: Bool
    /// A successful turn that an actual child's message started. Only the
    /// coordinator uses this to skip an unread finish or a return to the
    /// same question it was already told about.
    public var finishedChildMessageTurn: Bool

    public init(
        key: Key,
        title: String,
        projectRoot: String? = nil,
        externalRef: TaskExternalRef? = nil,
        question: String? = nil,
        pullRequestURL: String? = nil,
        mergedAt: Date? = nil,
        releaseAfterMerge: Bool = false,
        finishedChildMessageTurn: Bool = false
    ) {
        self.key = key
        self.title = title
        self.projectRoot = projectRoot
        self.externalRef = externalRef
        self.question = question
        self.pullRequestURL = pullRequestURL
        self.mergedAt = mergedAt
        self.releaseAfterMerge = releaseAfterMerge
        self.finishedChildMessageTurn = finishedChildMessageTurn
    }
}

extension TaskWebhookTaskState {
    /// A state saved before `releaseAfterMerge` has none.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(Key.self, forKey: .key)
        title = try container.decode(String.self, forKey: .title)
        projectRoot = try container.decodeIfPresent(String.self, forKey: .projectRoot)
        externalRef = try container.decodeIfPresent(TaskExternalRef.self, forKey: .externalRef)
        question = try container.decodeIfPresent(String.self, forKey: .question)
        pullRequestURL = try container.decodeIfPresent(String.self, forKey: .pullRequestURL)
        mergedAt = try container.decodeIfPresent(Date.self, forKey: .mergedAt)
        releaseAfterMerge = try container.decodeIfPresent(Bool.self, forKey: .releaseAfterMerge) ?? false
        finishedChildMessageTurn = try container.decodeIfPresent(Bool.self, forKey: .finishedChildMessageTurn) ?? false
    }
}

extension TaskWebhookTaskState.Key {
    /// A key saved before Toastty had alerts has none. An alert this build
    /// does not know, saved by a newer one, is left out, so the saved
    /// baseline still loads. A key saved before the critical level has
    /// none, and one saved before stops were counted has stop 0.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        group = try container.decode(String.self, forKey: .group)
        attention = try container.decodeIfPresent(String.self, forKey: .attention)
        merged = try container.decode(Bool.self, forKey: .merged)
        stop = try container.decodeIfPresent(Int.self, forKey: .stop) ?? 0
        alerts = try container.decodeIfPresent([String].self, forKey: .alerts)?.compactMap(TaskAlert.init(rawValue:)) ?? []
        critical = try container.decodeIfPresent(TaskCritical.self, forKey: .critical)
        questionIdentity = try container.decodeIfPresent(String.self, forKey: .questionIdentity)
    }
}

/// Turns task states, sampled about once a second, into webhook events.
///
/// A stage the live agent decides (needs you, running, idle) must hold for
/// `settleInterval` before it counts, so a status that flickers at a tool
/// boundary sends nothing. Stages the record decides (done, to ship,
/// archived), a merge, a deletion and a change of the critical level count
/// at once.
///
/// A retry that fails within the settle interval returns to the stage that
/// counted before. The key's `stop` tells it from a flicker: a new stop
/// settles and counts as a change of the stage does.
///
/// The alerts settle on a clock of their own and always wait the settle
/// interval. A change of the alerts while a stage settles does not restart
/// the stage's time, so the alerts never delay or hide a stage's event.
/// A change that counts carries the stage and the alerts that have settled.
///
/// The baseline is saved, so after a relaunch a task that already waited
/// sends nothing new, and a change made while Toastty was quit, such as a
/// merge on GitHub, still fires once.
public struct TaskWebhookEventDetector: Codable, Equatable, Sendable {
    public static let defaultSettleInterval: TimeInterval = 3

    /// A change of a task's stage or alerts that counted. `events` is
    /// empty for a change that fires no webhook event, such as To ship to
    /// Done, or a change of only the alerts.
    public struct Change: Equatable, Sendable {
        public var taskID: UUID
        public var events: [TaskWebhookEventType]
        public var state: TaskWebhookTaskState
        /// The key that counted before; `nil` for a new task.
        public var previous: TaskWebhookTaskState.Key?
    }

    /// The newest key seen that differs from the settled one.
    private struct Candidate: Codable, Equatable, Sendable {
        var key: TaskWebhookTaskState.Key
        /// Since when its stage has held.
        var since: Date
        /// Since when its alerts have held. `nil` in a candidate saved
        /// before alerts, which had none: then `since`.
        var alertsSince: Date?
    }

    /// The last state that counted for each task. `nil` until the first
    /// observation, which only records.
    public private(set) var baseline: [UUID: TaskWebhookTaskState]?
    private var candidates: [UUID: Candidate] = [:]

    public init(baseline: [UUID: TaskWebhookTaskState]? = nil) {
        self.baseline = baseline
    }

    public var isPrimed: Bool { baseline != nil }

    /// Forgets the baseline: the next observation records the current state
    /// and sends nothing. Used when the first webhook is approved, so it
    /// starts from now instead of replaying old changes.
    public mutating func reset() {
        baseline = nil
        candidates = [:]
    }

    public mutating func observe(
        _ current: [UUID: TaskWebhookTaskState],
        now: Date,
        settleInterval: TimeInterval = defaultSettleInterval
    ) -> [Change] {
        guard var settled = baseline else {
            baseline = current
            candidates = [:]
            return []
        }
        var changes: [Change] = []
        for (id, observed) in current.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            var state = observed
            guard var previous = settled[id] else {
                // A new task: what it is now counts as a change from nothing.
                settled[id] = state
                changes.append(Change(taskID: id, events: Self.events(from: nil, to: state.key), state: state, previous: nil))
                continue
            }
            // An outbox from before question identities already counted
            // an unchanged question. Record its identity without a wake.
            if previous.key.questionIdentity == nil, let identity = state.key.questionIdentity,
               previous.key.group == state.key.group, previous.key.attention == state.key.attention,
               previous.question == state.question {
                previous.key.questionIdentity = identity
            }
            if previous.key.group == state.key.group, previous.key.attention == state.key.attention {
                // Only a higher number is a new stop: one of two agents that
                // failed can close, which leaves the older failure.
                state.key.stop = max(previous.key.stop, state.key.stop)
            }
            if previous.key == state.key {
                candidates[id] = nil
                // Keep the payload fields current, such as a new title.
                settled[id] = state
                continue
            }
            let seen = candidates[id]
            let stageSince = seen.flatMap { $0.key.hasSameStage(as: state.key) ? $0.since : nil } ?? now
            let alertsSince = seen.flatMap { $0.key.alerts == state.key.alerts ? $0.alertsSince ?? $0.since : nil } ?? now
            candidates[id] = Candidate(key: state.key, since: stageSince, alertsSince: alertsSince)
            let stageCounts = previous.key.hasSameStage(as: state.key) == false
                && (state.key.isSettledByRecord || previous.key.merged != state.key.merged
                    || now.timeIntervalSince(stageSince) >= settleInterval)
            let alertsCount = previous.key.alerts != state.key.alerts && now.timeIntervalSince(alertsSince) >= settleInterval
            // The record decides the critical level, so it never waits.
            let criticalCounts = previous.key.critical != state.key.critical
            guard stageCounts || alertsCount || criticalCounts else { continue }
            var counted = state
            if stageCounts == false {
                counted.key.setStage(from: previous.key)
            }
            if alertsCount == false {
                counted.key.alerts = previous.key.alerts
            }
            if counted.key == state.key { candidates[id] = nil }
            settled[id] = counted
            changes.append(Change(
                taskID: id,
                events: Self.events(from: previous.key, to: counted.key),
                state: counted,
                previous: previous.key
            ))
        }
        for (id, previous) in settled where current[id] == nil {
            settled[id] = nil
            candidates[id] = nil
            changes.append(Change(taskID: id, events: [.deleted], state: previous, previous: previous.key))
        }
        baseline = settled
        return changes
    }

    /// The events a move from `previous` to `current` fires. `previous` is
    /// `nil` for a task that did not exist. The stage and the critical
    /// level count: a change of only the alerts fires none. `critical`
    /// fires when the level turns on, when it clears, and when it names
    /// another outage; it comes first.
    static func events(from previous: TaskWebhookTaskState.Key?, to current: TaskWebhookTaskState.Key) -> [TaskWebhookEventType] {
        var events: [TaskWebhookEventType] = []
        if previous?.critical != current.critical {
            events.append(.critical)
        }
        if current.merged, previous?.merged != true {
            events.append(.merged)
        }
        let previousGroup = previous?.group
        switch current.group {
        case "needsYou":
            if previousGroup != "needsYou" || previous?.attention != current.attention || previous?.stop != current.stop {
                events.append(.needsYou)
            }
        case "running":
            if previousGroup != "running" { events.append(.running) }
        case "idle":
            if previousGroup != "idle" { events.append(.idle) }
        case "done", "toShip":
            if previousGroup != "done", previousGroup != "toShip" { events.append(.done) }
        case "archived":
            if previousGroup != "archived" { events.append(.archived) }
        default:
            break
        }
        return events
    }
}

/// The JSON body Toastty POSTs. It names the task and where it stands;
/// the receiver reads the rest with `toastty task get`. The agent's reply,
/// the task's prompt and its attachments are never in it.
public struct TaskWebhookPayload: Codable, Equatable, Sendable {
    public struct Task: Codable, Equatable, Sendable {
        public struct Stage: Codable, Equatable, Sendable {
            public var group: String
            public var attention: String?
        }

        public var id: UUID
        public var title: String
        public var projectRoot: String?
        public var externalRef: TaskExternalRef?
        public var stage: Stage
        public var question: String?
        public var pullRequestURL: String?
        public var mergedAt: Date?
        /// `{reason, service, since}` while the task is critical, else
        /// null. Next to the stage, never in it.
        public var critical: TaskCritical?

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(title, forKey: .title)
            // Keys stay present as null, so receivers can rely on them.
            try container.encode(projectRoot, forKey: .projectRoot)
            try container.encode(externalRef, forKey: .externalRef)
            try container.encode(stage, forKey: .stage)
            try container.encode(question, forKey: .question)
            try container.encode(pullRequestURL, forKey: .pullRequestURL)
            try container.encode(mergedAt, forKey: .mergedAt)
            try container.encode(critical, forKey: .critical)
        }
    }

    public var version: Int
    public var eventID: UUID
    public var type: String
    public var occurredAt: Date
    public var webhook: String
    public var task: Task?

    public init(eventID: UUID, type: TaskWebhookEventType, occurredAt: Date, webhook: String, taskID: UUID, state: TaskWebhookTaskState) {
        self.version = 1
        self.eventID = eventID
        self.type = type.payloadType
        self.occurredAt = occurredAt
        self.webhook = webhook
        self.task = Task(
            id: taskID,
            title: state.title,
            projectRoot: state.projectRoot,
            externalRef: state.externalRef,
            stage: .init(group: state.key.group, attention: state.key.attention),
            question: state.question,
            pullRequestURL: state.pullRequestURL,
            mergedAt: state.mergedAt,
            critical: state.key.critical
        )
    }

    /// The event `webhook test` sends: no task.
    public static func test(eventID: UUID, occurredAt: Date, webhook: String) -> TaskWebhookPayload {
        TaskWebhookPayload(version: 1, eventID: eventID, type: "task.test", occurredAt: occurredAt, webhook: webhook, task: nil)
    }

    private init(version: Int, eventID: UUID, type: String, occurredAt: Date, webhook: String, task: Task?) {
        self.version = version
        self.eventID = eventID
        self.type = type
        self.occurredAt = occurredAt
        self.webhook = webhook
        self.task = task
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

public enum TaskWebhookSignature {
    /// `t=<unix>,v1=<hex HMAC-SHA256(secret, "<t>.<body>")>`.
    public static func header(secret: String, timestamp: Int, body: Data) -> String {
        var message = Data("\(timestamp).".utf8)
        message.append(body)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(secret.utf8)))
        return "t=\(timestamp),v1=" + mac.map { String(format: "%02x", $0) }.joined()
    }
}

/// What happens after a delivery attempt.
public enum TaskWebhookRetryPolicy {
    public enum Outcome: Equatable, Sendable {
        case delivered
        case retry
        /// The receiver refused the webhook itself: stop sending.
        case disable(reason: String)
        /// The receiver refused this event: drop it.
        case drop
    }

    /// Events older than this are dropped unsent.
    public static let maximumAge: TimeInterval = 24 * 3600
    public static let maximumDelay: TimeInterval = 600

    /// `statusCode` is `nil` when no response came: a timeout or a network
    /// error.
    public static func outcome(statusCode: Int?) -> Outcome {
        guard let statusCode else { return .retry }
        switch statusCode {
        case 200...299: return .delivered
        case 401, 403, 410: return .disable(reason: "HTTP \(statusCode)")
        case 408, 429, 500...599: return .retry
        default: return .drop
        }
    }

    /// The wait after `attempts` failed attempts: 5 s, 15 s, 45 s… up to
    /// 10 minutes.
    public static func delay(afterAttempts attempts: Int) -> TimeInterval {
        let exponent = max(0, min(attempts - 1, 10))
        return min(maximumDelay, 5 * pow(3, Double(exponent)))
    }
}
