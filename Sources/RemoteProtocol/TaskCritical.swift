import Foundation

/// A task's critical level: reported next to its stage wherever Toastty
/// reports the stage (`task get`, `task list`, the coordinator's wake
/// digest, webhook events and the paired iPhone's task summary), while the
/// task has the production-down mark (`task production-down`) and is not
/// Done or archived. It is not a stage: the stage still says what the task
/// waits for, such as Needs you while it asks and Running while a recovery
/// runs. A reader that does not know it reads the stage as before.
public struct TaskCritical: Codable, Equatable, Sendable {
    /// Why the task is critical. A raw string, so a level that a newer
    /// build sends or saves with another reason still decodes.
    public struct Reason: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// A production service is down (`task production-down`).
        public static let productionDown = Reason(rawValue: "productionDown")
    }

    public var reason: Reason
    /// The service that is down, in the words of whoever set the mark.
    public var service: String
    /// When the mark was set for this service.
    public var since: Date

    public init(reason: Reason, service: String, since: Date) {
        self.reason = reason
        self.service = service
        self.since = since
    }

    /// "Critical · vishal.emptyos.app down": the first line of a critical
    /// row or bar, on the Mac and the iPhone.
    public var headline: String {
        "Critical · \(service) down"
    }

    /// "19:51": when the outage began, as rows and bars show it, with the
    /// day when it began on another day.
    public func sinceText(now: Date = Date(), calendar: Calendar = .current) -> String {
        calendar.isDate(since, inSameDayAs: now)
            ? since.formatted(date: .omitted, time: .shortened)
            : since.formatted(date: .abbreviated, time: .shortened)
    }

    /// What a critical task does now, in the words its row and bar use:
    /// "asks you" while it waits for the user's answer to its question,
    /// "needs you" for anything else in Needs you, "recovery running"
    /// while it runs, else the stage's own word.
    public static func stateText(group: RemoteTaskGroup, asksUser: Bool) -> String {
        switch group {
        case .needsYou: asksUser ? "asks you" : "needs you"
        case .running: "recovery running"
        case .idle: "idle"
        case .toShip: "merged"
        case .done: "done"
        case .archived: "archived"
        }
    }
}

/// One critical task, as the coordinator's red bar and the red rows of the
/// Mac sidebar, the Tasks view and the iPhone's Home name it.
public struct CriticalTaskItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let critical: TaskCritical
    /// What the task does now, such as "asks you" or "recovery running";
    /// see `TaskCritical.stateText(group:asksUser:)`.
    public let state: String

    public init(id: UUID, title: String, critical: TaskCritical, state: String) {
        self.id = id
        self.title = title
        self.critical = critical
        self.state = state
    }

    /// The order a bar lists tasks in: the oldest outage first, so the
    /// order holds while the tasks change their stages.
    public static func precedes(_ lhs: CriticalTaskItem, _ rhs: CriticalTaskItem) -> Bool {
        lhs.critical.since != rhs.critical.since ? lhs.critical.since < rhs.critical.since : lhs.id.uuidString < rhs.id.uuidString
    }
}
