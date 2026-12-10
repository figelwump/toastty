import CoreState
import Foundation

/// Every task record, saved to `task-records.json` in the runtime config
/// directory.
///
/// Adding, removing and `save` write the file before they return and throw
/// when the disk refuses, so after a crash the file names every task space
/// and agent that setup made. `update` saves after a short delay: the
/// records are taken once at the end of the delay and encoded and written
/// off the main thread, so a burst of changes costs the main thread nothing
/// for the file.
@MainActor
final class TaskRecordStore: ObservableObject {
    private nonisolated static let currentSnapshotVersion = 1

    @Published private(set) var records: [TaskRecord]
    private var recordIndicesByID: [UUID: Int]?

    private let fileURL: URL?
    private let persistDebounceInterval: TimeInterval
    private let persistQueue = DispatchQueue(label: "toastty.task-records.persist")
    /// Takes the records for a delayed save at the end of the delay. Set
    /// while a delayed save waits, so a change during the wait joins it.
    private var pendingSnapshotTask: Task<Void, Never>?

    static func inMemory() -> TaskRecordStore {
        TaskRecordStore(fileURL: nil)
    }

    convenience init(runtimePaths: ToasttyRuntimePaths) {
        self.init(fileURL: runtimePaths.taskRecordsFileURL)
    }

    init(fileURL: URL?, persistDebounceInterval: TimeInterval = 0.25) {
        self.fileURL = fileURL
        self.persistDebounceInterval = persistDebounceInterval
        records = Self.loadRecords(from: fileURL)
    }

    func record(id: UUID) -> TaskRecord? {
        index(of: id).map { records[$0] }
    }

    private func index(of id: UUID) -> Int? {
        if recordIndicesByID == nil {
            recordIndicesByID = Dictionary(
                records.enumerated().map { ($0.element.id, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
        }
        return recordIndicesByID?[id]
    }

    func record(clientRequestID: String, source: TaskSource) -> TaskRecord? {
        records.first { $0.clientRequestID == clientRequestID && $0.source == source }
    }

    func record(taskSpaceWorkspaceID workspaceID: UUID) -> TaskRecord? {
        records.first { $0.taskSpaceWorkspaceID == workspaceID }
    }

    /// The open task space of the task that started this task space's task.
    /// The sidebar draws the task space under it, and Jump to Next Active
    /// visits it in that place.
    func linkedParentTaskSpaceID(of workspace: WorkspaceState, in state: AppState) -> UUID? {
        guard let parentTaskID = workspace.taskID.flatMap(record(id:))?.parentTaskID,
              let parentSpace = record(id: parentTaskID)?.taskSpaceWorkspaceID,
              state.workspacesByID[parentSpace] != nil else { return nil }
        return parentSpace
    }

    /// Adds a record and saves at once. When the save fails, the record is
    /// not added and the error is thrown.
    func insert(_ record: TaskRecord) throws {
        guard self.record(id: record.id) == nil else { return }
        try commit(records + [record], changesIndices: true)
    }

    /// Changes one record and saves at once. Use it for a setup step that
    /// made, or is about to make, something outside the record. When the
    /// save fails, the change is dropped and the error is thrown.
    @discardableResult
    func save(id: UUID, _ body: (inout TaskRecord) -> Void) throws -> TaskRecord? {
        guard let index = index(of: id) else { return nil }
        var next = records
        body(&next[index])
        guard next[index] != records[index] else { return next[index] }
        try commit(next)
        return next[index]
    }

    /// Changes one record and saves after a short delay.
    @discardableResult
    func update(id: UUID, _ body: (inout TaskRecord) -> Void) -> TaskRecord? {
        guard let index = index(of: id) else { return nil }
        var record = records[index]
        body(&record)
        guard record != records[index] else { return record }
        records[index] = record
        schedulePersist()
        return record
    }

    /// Changes any number of records and saves once, after a short delay.
    /// For a pass over every record: one `update` per record would encode
    /// the whole file each time.
    func updateEach(_ body: (inout TaskRecord) -> Void) {
        var next = records
        for index in next.indices {
            body(&next[index])
        }
        guard next != records else { return }
        records = next
        schedulePersist()
    }

    /// A release and the tasks it ships must be saved together.
    func saveEach(_ body: (inout TaskRecord) -> Void) throws {
        var next = records
        for index in next.indices {
            body(&next[index])
        }
        if next != records { try commit(next) }
    }

    /// Removes a record and saves at once. When the save fails, the record
    /// stays and the error is thrown.
    func remove(id: UUID) throws {
        guard index(of: id) != nil else { return }
        try commit(records.filter { $0.id != id }, changesIndices: true)
    }

    /// Writes every record now, including changes `update` left for a
    /// later write: before a step that must not run on unsaved state.
    func flush() throws {
        try commit(records)
    }

    /// Saves every record now, off the main thread: the records are taken
    /// here and the persist queue encodes and writes them at once, after
    /// any earlier write. For a mark that must not wait for the delayed
    /// save, such as a turn's start, but that the caller does not need on
    /// disk before it goes on. A failure is logged.
    func saveSoon() {
        guard let fileURL else { return }
        pendingSnapshotTask?.cancel()
        pendingSnapshotTask = nil
        persistQueue.async(execute: Self.delayedWriteWorkItem(records, to: fileURL))
    }

    func flushForTesting() {
        try? flush()
    }

    // MARK: - Persistence

    /// Writes `next` and only then publishes it, so memory never shows a
    /// state that the disk refused.
    private func commit(_ next: [TaskRecord], changesIndices: Bool = false) throws {
        if let fileURL {
            // `next` holds every change a waiting delayed save would take.
            pendingSnapshotTask?.cancel()
            pendingSnapshotTask = nil
            let data = try Self.encodeSnapshot(next)
            // The serial queue also finishes any earlier write first, so an
            // older snapshot can never land after this one.
            try persistQueue.sync {
                try Self.writeSnapshotData(data, to: fileURL)
            }
        }
        // Published observers see the previous records while the setter runs.
        // Invalidate afterwards so that any lookup in a callback uses that same order.
        records = next
        if changesIndices { recordIndicesByID = nil }
    }

    /// Saves the records after `persistDebounceInterval`: once for every
    /// change made in that time. The main thread only takes the records;
    /// the persist queue encodes and writes them, after any earlier write.
    private func schedulePersist() {
        guard fileURL != nil, pendingSnapshotTask == nil else { return }
        let delay = persistDebounceInterval
        pendingSnapshotTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let fileURL = self.fileURL else { return }
            self.pendingSnapshotTask = nil
            self.persistQueue.async(execute: Self.delayedWriteWorkItem(self.records, to: fileURL))
        }
    }

    /// Made outside the main actor: a closure formed in a main-actor method
    /// is main-actor isolated, and running it on the persist queue traps.
    private nonisolated static func delayedWriteWorkItem(_ records: [TaskRecord], to fileURL: URL) -> DispatchWorkItem {
        DispatchWorkItem {
            do {
                try writeSnapshotData(encodeSnapshot(records), to: fileURL)
            } catch {
                ToasttyLog.warning(
                    "Failed saving task records",
                    category: .tasks,
                    metadata: ["path": fileURL.path, "error": error.localizedDescription]
                )
            }
        }
    }

    private static func loadRecords(from fileURL: URL?) -> [TaskRecord] {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let snapshot = try JSONDecoder.taskRecords.decode(TaskRecordsSnapshot.self, from: data)
            guard snapshot.version == currentSnapshotVersion else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: [],
                        debugDescription: "Unsupported task records version: \(snapshot.version)"
                    )
                )
            }
            let records = snapshot.records.compactMap(\.record)
            if records.count < snapshot.records.count {
                let backupURL = backupFile(at: fileURL)
                ToasttyLog.warning(
                    "Dropped unreadable task records",
                    category: .tasks,
                    metadata: [
                        "dropped": String(snapshot.records.count - records.count),
                        "backup_path": backupURL?.path ?? "none",
                    ]
                )
            }
            return records
        } catch {
            let backupURL = backupFile(at: fileURL)
            ToasttyLog.warning(
                "Failed loading task records",
                category: .tasks,
                metadata: [
                    "path": fileURL.path,
                    "backup_path": backupURL?.path ?? "none",
                    "error": error.localizedDescription,
                ]
            )
            return []
        }
    }

    private nonisolated static func encodeSnapshot(_ records: [TaskRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(
            EncodableTaskRecordsSnapshot(version: currentSnapshotVersion, records: records)
        )
    }

    private nonisolated static func writeSnapshotData(_ data: Data, to fileURL: URL) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: [.atomic])
    }

    /// Copies the file aside before a later save replaces it, so records
    /// this version cannot read are not lost.
    private static func backupFile(at fileURL: URL) -> URL? {
        let backupURL = fileURL.deletingLastPathComponent().appending(
            path: "\(fileURL.lastPathComponent).corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)",
            directoryHint: .notDirectory
        )
        do {
            try FileManager.default.copyItem(at: fileURL, to: backupURL)
            return backupURL
        } catch {
            ToasttyLog.warning(
                "Failed backing up task records file",
                category: .tasks,
                metadata: ["path": fileURL.path, "error": error.localizedDescription]
            )
            return nil
        }
    }
}

private extension JSONDecoder {
    static var taskRecords: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private struct EncodableTaskRecordsSnapshot: Encodable {
    var version: Int
    var records: [TaskRecord]
}

/// Decodes each record on its own, so one unreadable record does not drop
/// the others.
private struct TaskRecordsSnapshot: Decodable {
    struct LossyRecord: Decodable {
        let record: TaskRecord?

        init(from decoder: any Decoder) throws {
            record = try? TaskRecord(from: decoder)
        }
    }

    var version: Int
    var records: [LossyRecord]
}
