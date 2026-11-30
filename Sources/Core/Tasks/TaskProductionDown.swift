import Foundation
import RemoteProtocol

/// An agent's mark that a production service that its task changed or uses
/// is down (`task.production-down`). Toastty shows the task as critical
/// while it is set (`TaskCritical`). The task's own agent sets it on its
/// task, and the coordinator on any task; Toastty never sets it from what
/// an agent writes. It stays across turns and stages, and clears when the
/// agent or the coordinator clears it, and when the task is Done or
/// archived.
public struct TaskProductionDown: Codable, Equatable, Sendable {
    /// Who set the mark. A raw string, so a record that a newer build
    /// wrote with another value still loads.
    public struct Setter: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// An agent session in the task's own task space.
        public static let taskAgent = Setter(rawValue: "taskAgent")
        public static let coordinator = Setter(rawValue: "coordinator")
    }

    /// The service that is down, in the agent's words, such as a host
    /// name. One line.
    public var service: String
    /// When the mark was set for this service. Setting it again for the
    /// same service keeps the time.
    public var since: Date
    public var setBy: Setter

    public init(service: String, since: Date, setBy: Setter) {
        self.service = service
        self.since = since
        self.setBy = setBy
    }

    /// The longest service name the mark keeps, in characters.
    public static let maximumServiceLength = 120
}

extension TaskCritical {
    /// The level of a task with this record and stage: `nil` without the
    /// production-down mark, and once the task is Done or archived, also
    /// before Toastty clears the mark itself. `stage` is `nil` where the
    /// caller does not know it; the record's own Done and archive marks
    /// still count then.
    public static func level(of record: TaskRecord, stage: TaskStage?) -> TaskCritical? {
        guard let mark = record.productionDown, record.doneAt == nil, record.archivedAt == nil,
              stage?.isFinished != true else { return nil }
        return TaskCritical(reason: .productionDown, service: mark.service, since: mark.since)
    }
}
