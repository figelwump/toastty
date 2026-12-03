import RemoteProtocol
import CodexReconciliation
import CoreState
import Foundation

struct ManagedAgentNativeSessionObservationContext: Equatable, Sendable {
    var managedSessionID: String
    var agent: AgentKind
    var panelID: UUID
    var cwd: String
    var launchStart: Date
    /// Set when the launch command already names the native session it resumes.
    /// Observation then only confirms that session; scan candidates with any
    /// other ID are discarded so a same-cwd neighbor can never be claimed.
    var expectedNativeSessionID: String? = nil
    /// Log-dedup marker: set once this observation has reported discarding
    /// every scanned candidate because none matched `expectedNativeSessionID`.
    var didLogExpectedNativeSessionIDMismatch: Bool = false
}

struct ManagedAgentNativeSessionCandidate: Equatable, Sendable {
    var agent: AgentKind
    var nativeSessionID: String
    var sessionFilePath: String
    var cwd: String
    var updatedAt: Date

    var claimKey: String {
        [
            agent.rawValue,
            nativeSessionID,
            sessionFilePath,
        ].joined(separator: "\u{0}")
    }
}

struct ManagedAgentNativeSessionScanResult: Equatable, Sendable {
    var candidates: [ManagedAgentNativeSessionCandidate]
    var summary: ManagedAgentNativeSessionScanSummary
}

struct ManagedAgentNativeSessionScanSummary: Equatable, Sendable {
    var candidateCount: Int
    var codexSnapshotFileCount: Int?
    var codexSnapshotCandidateCount: Int?
    var claudeSessionFileCount: Int?
    var claudeSessionCandidateCount: Int?

    var loggingMetadata: [String: String] {
        var metadata = [
            "last_candidate_count": String(candidateCount),
        ]
        if let codexSnapshotFileCount {
            metadata["codex_snapshot_file_count"] = String(codexSnapshotFileCount)
        }
        if let codexSnapshotCandidateCount {
            metadata["codex_snapshot_candidate_count"] = String(codexSnapshotCandidateCount)
        }
        if let claudeSessionFileCount {
            metadata["claude_session_file_count"] = String(claudeSessionFileCount)
        }
        if let claudeSessionCandidateCount {
            metadata["claude_session_candidate_count"] = String(claudeSessionCandidateCount)
        }
        return metadata
    }
}

struct ManagedAgentNativeSessionOwnershipState: Equatable, Sendable {
    var ownerByNativeSessionID: [NativeSessionID: NativeSessionOwnerSnapshot]
    var conflictedNativeSessionIDs: Set<NativeSessionID>

    static let empty = ManagedAgentNativeSessionOwnershipState(
        ownerByNativeSessionID: [:],
        conflictedNativeSessionIDs: []
    )
}

struct ManagedAgentNativeSessionResumeRecordOwner: Equatable, Sendable {
    var panelID: UUID
    var hasActiveSameAgentSession: Bool

    init(panelID: UUID, hasActiveSameAgentSession: Bool = false) {
        self.panelID = panelID
        self.hasActiveSameAgentSession = hasActiveSameAgentSession
    }
}

private struct ManagedAgentNativeSessionPendingClaim {
    var observation: ManagedAgentNativeSessionObservationContext
    var candidate: ManagedAgentNativeSessionCandidate
    var claim: NativeSessionClaim
    var scanSummary: ManagedAgentNativeSessionScanSummary
}

protocol ManagedAgentNativeSessionScanning: Sendable {
    func candidates(for observation: ManagedAgentNativeSessionObservationContext) async -> [ManagedAgentNativeSessionCandidate]
    func scan(for observation: ManagedAgentNativeSessionObservationContext) async -> ManagedAgentNativeSessionScanResult
}

extension ManagedAgentNativeSessionScanning {
    func scan(for observation: ManagedAgentNativeSessionObservationContext) async -> ManagedAgentNativeSessionScanResult {
        let candidates = await candidates(for: observation)
        return ManagedAgentNativeSessionScanResult(
            candidates: candidates,
            summary: ManagedAgentNativeSessionScanSummary(candidateCount: candidates.count)
        )
    }
}

@MainActor
protocol ManagedAgentNativeSessionObserving: AnyObject {
    func startObservation(_ observation: ManagedAgentNativeSessionObservationContext)
    func startObservationIfAbsent(_ observation: ManagedAgentNativeSessionObservationContext)
    func cancelObservation(sessionID: String)
}

extension ManagedAgentNativeSessionObserving {
    func startObservationIfAbsent(_ observation: ManagedAgentNativeSessionObservationContext) {
        startObservation(observation)
    }
}

struct ManagedAgentNativeSessionObserverTiming {
    var pollIntervalNanoseconds: UInt64
    var timeout: TimeInterval
    var sleep: @Sendable (UInt64) async -> Void

    init(
        pollIntervalNanoseconds: UInt64 = 1_000_000_000,
        timeout: TimeInterval = 90,
        sleep: @escaping @Sendable (UInt64) async -> Void = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.timeout = timeout
        self.sleep = sleep
    }
}

@MainActor
final class ManagedAgentNativeSessionObserverRegistry: ManagedAgentNativeSessionObserving {
    typealias ResumeRecordHandler = @MainActor (String, UUID, ManagedAgentResumeRecord) -> Void

    typealias OwnershipStateProvider = @MainActor () -> ManagedAgentNativeSessionOwnershipState
    typealias ResumeRecordOwnerResolver = @MainActor (AgentKind, String) -> ManagedAgentNativeSessionResumeRecordOwner?

    private var observationsBySessionID: [String: ManagedAgentNativeSessionObservationContext] = [:]
    private var scanCountBySessionID: [String: Int] = [:]
    private var latestScanSummaryBySessionID: [String: ManagedAgentNativeSessionScanSummary] = [:]
    private var refusedOwnedClaimKeysBySessionID: [String: Set<String>] = [:]
    private var observationLoopTask: Task<Void, Never>?
    private var observationLoopGeneration = 0
    private let scanner: any ManagedAgentNativeSessionScanning
    private let timing: ManagedAgentNativeSessionObserverTiming
    private let nowProvider: @Sendable () -> Date
    private let ownershipStateProvider: OwnershipStateProvider
    /// Resolves existing Claude panel owners before accepting a native session.
    /// Codex ownership decisions use CodexReconciliation instead.
    private let resumeRecordOwnerResolver: ResumeRecordOwnerResolver?
    private let resumeObservationChanged: @MainActor (String, String?) -> Void
    private let recordHandler: ResumeRecordHandler

    init(
        scanner: any ManagedAgentNativeSessionScanning,
        timing: ManagedAgentNativeSessionObserverTiming = ManagedAgentNativeSessionObserverTiming(),
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        ownershipStateProvider: @escaping OwnershipStateProvider = { .empty },
        resumeRecordOwnerResolver: ResumeRecordOwnerResolver? = nil,
        resumeObservationChanged: @escaping @MainActor (String, String?) -> Void = { _, _ in },
        recordHandler: @escaping ResumeRecordHandler
    ) {
        self.scanner = scanner
        self.timing = timing
        self.nowProvider = nowProvider
        self.ownershipStateProvider = ownershipStateProvider
        self.resumeRecordOwnerResolver = resumeRecordOwnerResolver
        self.resumeObservationChanged = resumeObservationChanged
        self.recordHandler = recordHandler
    }

    convenience init(
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore? = nil,
        fileManager: FileManager = .default,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(
            scanner: ManagedAgentNativeSessionFileScanner(),
            nowProvider: nowProvider,
            ownershipStateProvider: { [weak store, weak sessionRuntimeStore] in
                guard let appState = store?.state else { return .empty }
                return Self.codexOwnershipState(
                    appState: appState,
                    sessionRegistry: sessionRuntimeStore?.sessionRegistry
                )
            },
            resumeRecordOwnerResolver: { [weak store, weak sessionRuntimeStore] agent, nativeSessionID in
                guard let panelID = store?.state.panelIDOwningManagedAgentResumeRecord(
                    agent: agent,
                    nativeSessionID: nativeSessionID
                ) else {
                    return nil
                }
                let activeOwnerSession = sessionRuntimeStore?.sessionRegistry.activeSession(for: panelID)
                return ManagedAgentNativeSessionResumeRecordOwner(
                    panelID: panelID,
                    hasActiveSameAgentSession: activeOwnerSession?.agent == agent
                )
            },
            resumeObservationChanged: { [weak sessionRuntimeStore] sessionID, conversationID in
                sessionRuntimeStore?.setObservedResumeConversation(sessionID: sessionID, conversationID: conversationID)
            },
            recordHandler: { [weak store, weak sessionRuntimeStore] managedSessionID, panelID, record in
                guard let scopedRecord = Self.resumeRecord(
                    record,
                    applyingScopeFrom: sessionRuntimeStore,
                    managedSessionID: managedSessionID,
                    panelID: panelID
                ) else {
                    return
                }
                _ = sessionRuntimeStore?.confirmNativeSessionBinding(
                    managedSessionID: managedSessionID,
                    panelID: panelID,
                    record: scopedRecord
                )
                // Resume metadata remains useful even when the current
                // managed-session lifecycle cannot grant remote authority.
                // Publication and authorization are intentionally separate.
                _ = store?.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: scopedRecord))
            }
        )
        _ = fileManager
    }

    static func resumeRecord(
        _ record: ManagedAgentResumeRecord,
        applyingScopeFrom sessionRuntimeStore: SessionRuntimeStore?,
        managedSessionID: String,
        panelID: UUID
    ) -> ManagedAgentResumeRecord? {
        guard let sessionRuntimeStore else { return record }
        guard let activeSession = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: managedSessionID),
              activeSession.panelID == panelID else {
            return nil
        }

        var scopedRecord = record
        scopedRecord.scopedWorkspaceIDs = activeSession.scopedWorkspaceIDs
        return scopedRecord
    }

    /// Builds the complete provider-scoped ownership half of the evaluator
    /// snapshot. Persisted records are authoritative for native IDs and paths;
    /// the runtime registry classifies their managed owners as active, inactive,
    /// or no longer retained. Duplicate panel owners fail closed explicitly.
    static func codexOwnershipState(
        appState: AppState,
        sessionRegistry: SessionRegistry?
    ) -> ManagedAgentNativeSessionOwnershipState {
        var persistedRecordsByNativeSessionID: [
            NativeSessionID: [UUID: ManagedAgentResumeRecord]
        ] = [:]
        for workspace in appState.workspacesByID.values {
            for (panelID, panelState) in workspace.allPanelsByID {
                guard case .terminal(let terminalState) = panelState,
                      let record = terminalState.resumeRecord,
                      record.agent == .codex,
                      let nativeSessionID = NativeSessionID(record.nativeSessionID) else {
                    continue
                }
                persistedRecordsByNativeSessionID[nativeSessionID, default: [:]][panelID] = record
            }
        }

        var ownerByNativeSessionID: [NativeSessionID: NativeSessionOwnerSnapshot] = [:]
        var conflictedNativeSessionIDs = Set<NativeSessionID>()
        for (nativeSessionID, recordsByPanelID) in persistedRecordsByNativeSessionID {
            guard recordsByPanelID.count == 1,
                  let (panelID, record) = recordsByPanelID.first else {
                conflictedNativeSessionIDs.insert(nativeSessionID)
                continue
            }
            let rolloutPath = Self.normalizedPath(record.sessionFilePath).flatMap(RolloutPath.init)
            if let activeSession = sessionRegistry?.activeSession(for: panelID),
               activeSession.agent == .codex,
               let managedSessionID = ManagedSessionID(activeSession.sessionID) {
                ownerByNativeSessionID[nativeSessionID] = .activeManaged(
                    managedSessionID: managedSessionID,
                    rolloutPath: rolloutPath
                )
                continue
            }
            let previousSession = sessionRegistry?.sessionsByID.values
                .filter { $0.panelID == panelID && $0.agent == .codex }
                .max { lhs, rhs in
                    if lhs.updatedAt == rhs.updatedAt {
                        return lhs.sessionID < rhs.sessionID
                    }
                    return lhs.updatedAt < rhs.updatedAt
                }
            if let previousSession,
               let managedSessionID = ManagedSessionID(previousSession.sessionID) {
                ownerByNativeSessionID[nativeSessionID] = .inactivePreviousManaged(
                    managedSessionID: managedSessionID,
                    rolloutPath: rolloutPath
                )
            } else {
                ownerByNativeSessionID[nativeSessionID] = .inactivePersistedClaim(
                    rolloutPath: rolloutPath
                )
            }
        }

        return ManagedAgentNativeSessionOwnershipState(
            ownerByNativeSessionID: ownerByNativeSessionID,
            conflictedNativeSessionIDs: conflictedNativeSessionIDs
        )
    }

    deinit {
        observationLoopTask?.cancel()
    }

    func startObservation(_ observation: ManagedAgentNativeSessionObservationContext) {
        guard observation.agent == .codex || observation.agent == .claude else {
            return
        }
        guard let cwd = Self.normalizedPath(observation.cwd) else {
            ToasttyLog.info(
                "Skipping managed agent native session observation because cwd is unavailable",
                category: .terminal,
                metadata: [
                    "session_id": observation.managedSessionID,
                    "agent": observation.agent.rawValue,
                    "panel_id": observation.panelID.uuidString,
                ]
            )
            return
        }

        var normalizedObservation = observation
        normalizedObservation.cwd = cwd
        let previousExpectedID = observationsBySessionID[observation.managedSessionID]?.expectedNativeSessionID
        observationsBySessionID[observation.managedSessionID] = normalizedObservation
        if previousExpectedID != normalizedObservation.expectedNativeSessionID {
            resumeObservationChanged(observation.managedSessionID, normalizedObservation.expectedNativeSessionID)
        }
        scanCountBySessionID[observation.managedSessionID] = 0
        latestScanSummaryBySessionID.removeValue(forKey: observation.managedSessionID)
        refusedOwnedClaimKeysBySessionID.removeValue(forKey: observation.managedSessionID)
        ToasttyLog.info(
            "Started managed agent native session observation",
            category: .terminal,
            metadata: [
                "session_id": observation.managedSessionID,
                "agent": observation.agent.rawValue,
                "panel_id": observation.panelID.uuidString,
                "cwd": cwd,
                "expected_native_session_id": observation.expectedNativeSessionID ?? "none",
                "timeout_seconds": Self.formattedSeconds(timing.timeout),
                "poll_interval_seconds": Self.formattedSeconds(
                    TimeInterval(timing.pollIntervalNanoseconds) / 1_000_000_000
                ),
            ]
        )
        scheduleObservationLoopIfNeeded()
    }

    func startObservationIfAbsent(_ observation: ManagedAgentNativeSessionObservationContext) {
        guard observationsBySessionID[observation.managedSessionID] == nil else {
            return
        }
        startObservation(observation)
    }

    func cancelObservation(sessionID: String) {
        _ = removeObservation(sessionID: sessionID)
        scanCountBySessionID.removeValue(forKey: sessionID)
        latestScanSummaryBySessionID.removeValue(forKey: sessionID)
        refusedOwnedClaimKeysBySessionID.removeValue(forKey: sessionID)
        if observationsBySessionID.isEmpty {
            observationLoopTask?.cancel()
            observationLoopTask = nil
        }
    }

    private func removeObservation(sessionID: String) -> ManagedAgentNativeSessionObservationContext? {
        let observation = observationsBySessionID.removeValue(forKey: sessionID)
        if observation?.expectedNativeSessionID != nil {
            resumeObservationChanged(sessionID, nil)
        }
        return observation
    }

    func evaluatePendingObservationsForTesting() async {
        await evaluatePendingObservations()
    }

    func expireTimedOutObservationsForTesting() {
        expireTimedOutObservations()
    }

    var activeObservationCountForTesting: Int {
        observationsBySessionID.count
    }

    var scanBookkeepingEntryCountForTesting: Int {
        scanCountBySessionID.count
            + latestScanSummaryBySessionID.count
            + refusedOwnedClaimKeysBySessionID.count
    }

    var hasObservationLoopTaskForTesting: Bool {
        observationLoopTask != nil
    }

    private func scheduleObservationLoopIfNeeded() {
        guard observationLoopTask == nil else { return }
        observationLoopGeneration += 1
        let generation = observationLoopGeneration
        observationLoopTask = Task { @MainActor [weak self] in
            await self?.runObservationLoop(generation: generation)
        }
    }

    private func runObservationLoop(generation: Int) async {
        await Task.yield()
        while Task.isCancelled == false {
            await evaluatePendingObservations()
            expireTimedOutObservations()
            guard observationsBySessionID.isEmpty == false else {
                clearObservationLoopTask(ifGeneration: generation)
                return
            }
            await timing.sleep(timing.pollIntervalNanoseconds)
        }
        clearObservationLoopTask(ifGeneration: generation)
    }

    /// A cancelled loop task can resume from a suspended scan after a newer
    /// loop has already been scheduled; only the current generation may drop
    /// the task reference, or it would orphan the live loop.
    private func clearObservationLoopTask(ifGeneration generation: Int) {
        guard generation == observationLoopGeneration else { return }
        observationLoopTask = nil
    }

    private func evaluatePendingObservations() async {
        guard observationsBySessionID.isEmpty == false else { return }

        var pendingCodexClaims: [ManagedAgentNativeSessionPendingClaim] = []
        var legacyClaudeCandidateBySessionID: [String: ManagedAgentNativeSessionCandidate] = [:]
        for observation in observationsBySessionID.values {
            let result = await scanner.scan(for: observation)
            // The observation may have been cancelled (e.g. by a hook-driven
            // capture) while the scan was suspended; writing bookkeeping for
            // it here would leak entries no cleanup path removes.
            guard observationsBySessionID[observation.managedSessionID] != nil else {
                continue
            }
            scanCountBySessionID[observation.managedSessionID, default: 0] += 1
            latestScanSummaryBySessionID[observation.managedSessionID] = result.summary
            if observation.agent == .claude {
                collectLegacyClaudeCandidate(
                    result,
                    observation: observation,
                    into: &legacyClaudeCandidateBySessionID
                )
                continue
            }
            guard observation.agent == .codex else { continue }
            guard let managedSessionID = ManagedSessionID(observation.managedSessionID),
                  let source = NativeSessionClaimSource("native-session-file-scan") else {
                continue
            }
            for candidate in result.candidates where candidate.agent == observation.agent {
                guard let nativeSessionID = NativeSessionID(candidate.nativeSessionID),
                      let normalizedSessionFilePath = Self.normalizedPath(candidate.sessionFilePath),
                      let rolloutPath = RolloutPath(normalizedSessionFilePath) else {
                    continue
                }
                pendingCodexClaims.append(
                    ManagedAgentNativeSessionPendingClaim(
                        observation: observation,
                        candidate: candidate,
                        claim: NativeSessionClaim(
                            managedSessionID: managedSessionID,
                            nativeSessionID: nativeSessionID,
                            rolloutPath: rolloutPath,
                            source: source
                        ),
                        scanSummary: result.summary
                    )
                )
            }
        }

        // Scanning is async and MainActor-reentrant. An observation scanned
        // early in this batch may have been cancelled or replaced while a
        // later scan was suspended; exclude it before it can make a live
        // sibling's otherwise-valid claim look ambiguous.
        pendingCodexClaims.removeAll { pending in
            guard let current = observationsBySessionID[pending.observation.managedSessionID] else {
                return true
            }
            return current.agent != pending.observation.agent ||
                current.panelID != pending.observation.panelID ||
                current.cwd != pending.observation.cwd ||
                current.launchStart != pending.observation.launchStart ||
                current.expectedNativeSessionID != pending.observation.expectedNativeSessionID
        }

        // Evaluate every claim against one complete point-in-time snapshot
        // before applying any accepted result. Ambiguous groups therefore
        // cannot partially update resume records based on iteration order.
        let snapshot = codexReconciliationSnapshot()
        let decisions = NativeSessionClaimEvaluator.evaluate(
            claims: pendingCodexClaims.map(\.claim),
            snapshot: snapshot
        )
        let evaluatedClaims = Array(zip(pendingCodexClaims, decisions))

        logRejectedClaims(evaluatedClaims)

        var appliedBindings = Set<AcceptedNativeSessionBinding>()
        for (pending, decision) in evaluatedClaims {
            guard case .accepted(let binding) = decision,
                  appliedBindings.insert(binding).inserted else {
                continue
            }
            let managedSessionID = pending.observation.managedSessionID
            guard let observation = removeObservation(sessionID: managedSessionID) else { continue }
            scanCountBySessionID.removeValue(forKey: managedSessionID)
            latestScanSummaryBySessionID.removeValue(forKey: managedSessionID)
            refusedOwnedClaimKeysBySessionID.removeValue(forKey: managedSessionID)
            let record = ManagedAgentResumeRecord(
                agent: pending.candidate.agent,
                nativeSessionID: binding.nativeSessionID.rawValue,
                sessionFilePath: binding.rolloutPath?.rawValue ?? pending.candidate.sessionFilePath,
                cwd: pending.candidate.cwd,
                capturedAt: nowProvider()
            )
            recordHandler(managedSessionID, observation.panelID, record)
            ToasttyLog.info(
                "Captured managed agent native resume record",
                category: .terminal,
                metadata: [
                    "session_id": managedSessionID,
                    "agent": pending.candidate.agent.rawValue,
                    "panel_id": observation.panelID.uuidString,
                    "native_session_id": binding.nativeSessionID.rawValue,
                    "session_file": binding.rolloutPath?.rawValue ?? pending.candidate.sessionFilePath,
                    "cwd": pending.candidate.cwd,
                ]
            )
        }

        applyLegacyClaudeCandidates(legacyClaudeCandidateBySessionID)
    }

    /// Claude remains on the pre-reconciliation claim policy during the
    /// provider-by-provider migration. Keep this behavior byte-for-byte scoped
    /// here; Codex never enters this path.
    private func collectLegacyClaudeCandidate(
        _ result: ManagedAgentNativeSessionScanResult,
        observation: ManagedAgentNativeSessionObservationContext,
        into candidateBySessionID: inout [String: ManagedAgentNativeSessionCandidate]
    ) {
        var candidates = result.candidates
        if let expectedNativeSessionID = observation.expectedNativeSessionID {
            candidates = candidates.filter { candidate in
                candidate.nativeSessionID.caseInsensitiveCompare(expectedNativeSessionID) == .orderedSame
            }
            if candidates.isEmpty,
               result.candidates.isEmpty == false,
               observation.didLogExpectedNativeSessionIDMismatch == false {
                observationsBySessionID[observation.managedSessionID]?.didLogExpectedNativeSessionIDMismatch = true
                ToasttyLog.info(
                    "Discarded scanned native session candidates that do not match the expected resume session",
                    category: .terminal,
                    metadata: [
                        "session_id": observation.managedSessionID,
                        "agent": observation.agent.rawValue,
                        "panel_id": observation.panelID.uuidString,
                        "expected_native_session_id": expectedNativeSessionID,
                        "discarded_candidate_count": String(result.candidates.count),
                    ]
                )
            }
        }
        if candidates.count == 1 {
            candidateBySessionID[observation.managedSessionID] = candidates[0]
        } else if candidates.count > 1 {
            var metadata = [
                "session_id": observation.managedSessionID,
                "agent": observation.agent.rawValue,
                "panel_id": observation.panelID.uuidString,
                "cwd": observation.cwd,
                "candidate_count": String(candidates.count),
                "scan_count": String(scanCountBySessionID[observation.managedSessionID] ?? 0),
            ]
            metadata.merge(result.summary.loggingMetadata) { _, new in new }
            ToasttyLog.info(
                "Leaving managed agent resume record unchanged because native session observation is ambiguous",
                category: .terminal,
                metadata: metadata
            )
        }
    }

    private func applyLegacyClaudeCandidates(
        _ scannedCandidatesBySessionID: [String: ManagedAgentNativeSessionCandidate]
    ) {
        var candidateBySessionID = scannedCandidatesBySessionID
        let groupedByClaim = Dictionary(grouping: candidateBySessionID) { entry in
            entry.value.claimKey
        }
        for duplicateClaim in groupedByClaim.values where duplicateClaim.count > 1 {
            for entry in duplicateClaim {
                candidateBySessionID.removeValue(forKey: entry.key)
            }
            let sessionIDs = duplicateClaim.map(\.key).sorted().joined(separator: ",")
            ToasttyLog.info(
                "Leaving managed agent resume records unchanged because a native session matched multiple observers",
                category: .terminal,
                metadata: [
                    "session_ids": sessionIDs,
                    "candidate_session_id": duplicateClaim.first?.value.nativeSessionID ?? "unknown",
                    "candidate_file": duplicateClaim.first?.value.sessionFilePath ?? "unknown",
                ]
            )
        }

        for (managedSessionID, candidate) in candidateBySessionID {
            guard let observation = observationsBySessionID[managedSessionID],
                  observation.agent == .claude else {
                continue
            }
            if let owner = resumeRecordOwnerResolver?(candidate.agent, candidate.nativeSessionID),
               owner.panelID != observation.panelID,
               observation.expectedNativeSessionID == nil || owner.hasActiveSameAgentSession {
                if refusedOwnedClaimKeysBySessionID[managedSessionID, default: []]
                    .insert(candidate.claimKey).inserted {
                    ToasttyLog.info(
                        "Leaving managed agent resume record unchanged because the native session is owned by another panel",
                        category: .terminal,
                        metadata: [
                            "session_id": managedSessionID,
                            "agent": candidate.agent.rawValue,
                            "panel_id": observation.panelID.uuidString,
                            "owner_panel_id": owner.panelID.uuidString,
                            "native_session_id": candidate.nativeSessionID,
                            "expected_native_session_id": observation.expectedNativeSessionID ?? "none",
                            "owner_has_active_same_agent_session": owner.hasActiveSameAgentSession ? "true" : "false",
                        ]
                    )
                }
                continue
            }

            _ = removeObservation(sessionID: managedSessionID)
            scanCountBySessionID.removeValue(forKey: managedSessionID)
            latestScanSummaryBySessionID.removeValue(forKey: managedSessionID)
            refusedOwnedClaimKeysBySessionID.removeValue(forKey: managedSessionID)
            let record = ManagedAgentResumeRecord(
                agent: candidate.agent,
                nativeSessionID: candidate.nativeSessionID,
                sessionFilePath: candidate.sessionFilePath,
                cwd: candidate.cwd,
                capturedAt: nowProvider()
            )
            recordHandler(managedSessionID, observation.panelID, record)
            ToasttyLog.info(
                "Captured managed agent native resume record",
                category: .terminal,
                metadata: [
                    "session_id": managedSessionID,
                    "agent": candidate.agent.rawValue,
                    "panel_id": observation.panelID.uuidString,
                    "native_session_id": candidate.nativeSessionID,
                    "session_file": candidate.sessionFilePath,
                    "cwd": candidate.cwd,
                ]
            )
        }
    }

    private func codexReconciliationSnapshot() -> NativeSessionOwnershipSnapshot {
        let ownershipState = ownershipStateProvider()
        var expectedByManagedSessionID: [ManagedSessionID: NativeSessionID] = [:]
        for observation in observationsBySessionID.values where observation.agent == .codex {
            guard let expectedRawValue = observation.expectedNativeSessionID,
                  let managedSessionID = ManagedSessionID(observation.managedSessionID),
                  let nativeSessionID = NativeSessionID(expectedRawValue) else {
                continue
            }
            expectedByManagedSessionID[managedSessionID] = nativeSessionID
        }
        return NativeSessionOwnershipSnapshot(
            ownerByNativeSessionID: ownershipState.ownerByNativeSessionID,
            expectedNativeSessionIDByManagedSessionID: expectedByManagedSessionID,
            conflictedNativeSessionIDs: ownershipState.conflictedNativeSessionIDs
        )
    }

    private func logRejectedClaims(
        _ evaluatedClaims: [(ManagedAgentNativeSessionPendingClaim, NativeSessionClaimDecision)]
    ) {
        let byManagedSession = Dictionary(grouping: evaluatedClaims) { entry in
            entry.0.observation.managedSessionID
        }
        for (managedSessionID, entries) in byManagedSession {
            guard let first = entries.first else { continue }
            let decisions = entries.map(\.1)
            if decisions.allSatisfy({ $0 == .rejected(.expectationMismatch) }),
               first.0.observation.didLogExpectedNativeSessionIDMismatch == false {
                observationsBySessionID[managedSessionID]?.didLogExpectedNativeSessionIDMismatch = true
                ToasttyLog.info(
                    "Discarded scanned native session candidates that do not match the expected resume session",
                    category: .terminal,
                    metadata: [
                        "session_id": managedSessionID,
                        "agent": first.0.observation.agent.rawValue,
                        "panel_id": first.0.observation.panelID.uuidString,
                        "expected_native_session_id": first.0.observation.expectedNativeSessionID ?? "none",
                        "discarded_candidate_count": String(entries.count),
                    ]
                )
            }

            let hasLocalAmbiguity = decisions.contains(
                .rejected(.managedSessionOfferedMultipleNativeSessions)
            ) || decisions.contains(.rejected(.conflictingSimultaneousRolloutPaths))
            if hasLocalAmbiguity {
                var metadata = [
                    "session_id": managedSessionID,
                    "agent": first.0.observation.agent.rawValue,
                    "panel_id": first.0.observation.panelID.uuidString,
                    "cwd": first.0.observation.cwd,
                    "candidate_count": String(entries.count),
                    "scan_count": String(scanCountBySessionID[managedSessionID] ?? 0),
                ]
                metadata.merge(first.0.scanSummary.loggingMetadata) { _, new in new }
                ToasttyLog.info(
                    "Leaving managed agent resume record unchanged because native session observation is ambiguous",
                    category: .terminal,
                    metadata: metadata
                )
            }
        }

        let multiObserverClaims = evaluatedClaims.filter { entry in
            entry.1 == .rejected(.nativeSessionOfferedToMultipleManagedSessions)
        }
        for entries in Dictionary(grouping: multiObserverClaims, by: { $0.0.claim.nativeSessionID }).values {
            ToasttyLog.info(
                "Leaving managed agent resume records unchanged because a native session matched multiple observers",
                category: .terminal,
                metadata: [
                    "session_ids": entries.map { $0.0.observation.managedSessionID }.sorted().joined(separator: ","),
                    "candidate_session_id": entries.first?.0.candidate.nativeSessionID ?? "unknown",
                    "candidate_file": entries.first?.0.candidate.sessionFilePath ?? "unknown",
                ]
            )
        }

        for (pending, decision) in evaluatedClaims {
            let reason: NativeSessionClaimRejectionReason
            guard case .rejected(let rejectedReason) = decision else { continue }
            reason = rejectedReason
            guard reason == .ownedByDifferentActiveManagedSession ||
                    reason == .inactiveOwnerRequiresMatchingResumeExpectation ||
                    reason == .conflictingSnapshotOwners else {
                continue
            }
            let managedSessionID = pending.observation.managedSessionID
            if refusedOwnedClaimKeysBySessionID[managedSessionID, default: []]
                .insert(pending.candidate.claimKey).inserted {
                ToasttyLog.info(
                    "Leaving managed agent resume record unchanged because the native session ownership claim was rejected",
                    category: .terminal,
                    metadata: [
                        "session_id": managedSessionID,
                        "agent": pending.candidate.agent.rawValue,
                        "panel_id": pending.observation.panelID.uuidString,
                        "native_session_id": pending.candidate.nativeSessionID,
                        "expected_native_session_id": pending.observation.expectedNativeSessionID ?? "none",
                        "rejection_reason": String(describing: reason),
                    ]
                )
            }
        }
    }

    private func expireTimedOutObservations() {
        let now = nowProvider()
        let timedOutSessionIDs = observationsBySessionID.values.compactMap { observation -> String? in
            guard now.timeIntervalSince(observation.launchStart) >= timing.timeout else {
                return nil
            }
            return observation.managedSessionID
        }
        for sessionID in timedOutSessionIDs {
            guard let observation = removeObservation(sessionID: sessionID) else {
                continue
            }
            let elapsedSeconds = now.timeIntervalSince(observation.launchStart)
            var metadata = [
                "session_id": sessionID,
                "agent": observation.agent.rawValue,
                "panel_id": observation.panelID.uuidString,
                "cwd": observation.cwd,
                "expected_native_session_id": observation.expectedNativeSessionID ?? "none",
                "elapsed_seconds": Self.formattedSeconds(elapsedSeconds),
                "timeout_seconds": Self.formattedSeconds(timing.timeout),
                "scan_count": String(scanCountBySessionID[sessionID] ?? 0),
            ]
            if let summary = latestScanSummaryBySessionID[sessionID] {
                metadata.merge(summary.loggingMetadata) { _, new in new }
            }
            scanCountBySessionID.removeValue(forKey: sessionID)
            latestScanSummaryBySessionID.removeValue(forKey: sessionID)
            refusedOwnedClaimKeysBySessionID.removeValue(forKey: sessionID)
            ToasttyLog.info(
                "Leaving managed agent resume record unchanged because native session observation timed out",
                category: .terminal,
                metadata: metadata
            )
        }
    }

    private static func normalizedPath(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let normalized = (expanded as NSString).standardizingPath
        guard normalized.isEmpty == false else { return nil }
        return normalized
    }

    private static func formattedSeconds(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", seconds)
    }
}

actor ManagedAgentNativeSessionFileScanner: ManagedAgentNativeSessionScanning {
    private let codexSessionsDirectory: URL
    private let codexShellSnapshotsDirectory: URL
    private let claudeProjectsDirectory: URL

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        codexSessionsDirectory = homeDirectory
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        codexShellSnapshotsDirectory = homeDirectory
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("shell_snapshots", isDirectory: true)
        claudeProjectsDirectory = homeDirectory
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
    }

    init(
        codexSessionsDirectory: URL,
        claudeProjectsDirectory: URL,
        codexShellSnapshotsDirectory: URL? = nil
    ) {
        self.codexSessionsDirectory = codexSessionsDirectory
        self.codexShellSnapshotsDirectory = codexShellSnapshotsDirectory
            ?? codexSessionsDirectory
                .deletingLastPathComponent()
                .appendingPathComponent("shell_snapshots", isDirectory: true)
        self.claudeProjectsDirectory = claudeProjectsDirectory
    }

    func candidates(for observation: ManagedAgentNativeSessionObservationContext) async -> [ManagedAgentNativeSessionCandidate] {
        await scan(for: observation).candidates
    }

    /// Looks up an explicit provider ID for a task saved before Toastty kept
    /// the conversation with the task. A working directory alone is never
    /// enough to identify a transcript.
    func savedTaskConversation(agent: AgentKind, id: UUID, cwd: String) -> ManagedAgentResumeRecord? {
        let nativeID = id.uuidString.lowercased()
        let path: String
        switch agent {
        case .codex:
            let matches = codexSessionMetadataMatching(sessionID: nativeID)
                .filter { $0.cwd == normalizedPath(cwd) }
            guard matches.count == 1, let match = matches.first else { return nil }
            path = match.sessionFilePath
        case .claude:
            let project = claudeProjectsDirectory.appendingPathComponent(claudeProjectDirectoryName(for: cwd))
            let file = project.appendingPathComponent(nativeID + ".jsonl")
            guard jsonObjects(fromPrefixOf: file, maxLines: 20).contains(where: {
                ($0["sessionId"] as? String).flatMap(UUID.init(uuidString:)) == id
                    && normalizedPath($0["cwd"] as? String) == normalizedPath(cwd)
            }) else { return nil }
            path = file.path
        default:
            return nil
        }
        return ManagedAgentResumeRecord(agent: agent, nativeSessionID: nativeID,
                                        sessionFilePath: path, cwd: cwd, capturedAt: Date())
    }

    func scan(for observation: ManagedAgentNativeSessionObservationContext) async -> ManagedAgentNativeSessionScanResult {
        switch observation.agent {
        case .codex:
            return codexScanResult(for: observation)
        case .claude:
            return claudeScanResult(for: observation)
        default:
            return ManagedAgentNativeSessionScanResult(
                candidates: [],
                summary: ManagedAgentNativeSessionScanSummary(candidateCount: 0)
            )
        }
    }
}

private extension ManagedAgentNativeSessionFileScanner {
    static let codexSnapshotLaunchTolerance: TimeInterval = 2
    static let codexSnapshotCaptureWindow: TimeInterval = 90
    static let codexNativeSessionIDPattern = try! NSRegularExpression(
        pattern: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#
    )

    func codexScanResult(
        for observation: ManagedAgentNativeSessionObservationContext
    ) -> ManagedAgentNativeSessionScanResult {
        // Codex identity comes from hook events first; shell snapshots are the
        // only scan evidence strong enough to act on (they name this pane's
        // TOASTTY session). There is deliberately no cwd-only fallback: an
        // idle resumed session never touches its JSONL while a busy same-cwd
        // neighbor does, so cwd matching misattributes sessions and the
        // resulting duplicate pruning destroys the rightful pane's record.
        // Timing out is safer than claiming another pane's session.
        let snapshotFiles = codexShellSnapshotFiles(for: observation)
        let snapshotCandidates = deduplicatedCandidates(
            codexShellSnapshotCandidates(from: snapshotFiles, for: observation)
        )
        return ManagedAgentNativeSessionScanResult(
            candidates: snapshotCandidates,
            summary: ManagedAgentNativeSessionScanSummary(
                candidateCount: snapshotCandidates.count,
                codexSnapshotFileCount: snapshotFiles.count,
                codexSnapshotCandidateCount: snapshotCandidates.count
            )
        )
    }

    func claudeScanResult(
        for observation: ManagedAgentNativeSessionObservationContext
    ) -> ManagedAgentNativeSessionScanResult {
        let projectDirectoryName = claudeProjectDirectoryName(for: observation.cwd)
        let projectDirectoryURL = claudeProjectsDirectory.appendingPathComponent(projectDirectoryName, isDirectory: true)
        let sessionFiles = jsonlFiles(
            under: projectDirectoryURL,
            modifiedAtOrAfter: observation.launchStart
        )
        let sessionCandidates = sessionFiles.compactMap { fileURL -> ManagedAgentNativeSessionCandidate? in
            guard let metadata = claudeSessionMetadata(from: fileURL, cwd: observation.cwd) else {
                return nil
            }
            return ManagedAgentNativeSessionCandidate(
                agent: .claude,
                nativeSessionID: metadata.sessionID,
                sessionFilePath: fileURL.path,
                cwd: observation.cwd,
                updatedAt: metadata.updatedAt
            )
        }
        return ManagedAgentNativeSessionScanResult(
            candidates: sessionCandidates,
            summary: ManagedAgentNativeSessionScanSummary(
                candidateCount: sessionCandidates.count,
                claudeSessionFileCount: sessionFiles.count,
                claudeSessionCandidateCount: sessionCandidates.count
            )
        )
    }

    func codexShellSnapshotCandidates(
        for observation: ManagedAgentNativeSessionObservationContext
    ) -> [ManagedAgentNativeSessionCandidate] {
        codexShellSnapshotCandidates(from: codexShellSnapshotFiles(for: observation), for: observation)
    }

    func codexShellSnapshotCandidates(
        from snapshotURLs: [URL],
        for observation: ManagedAgentNativeSessionObservationContext
    ) -> [ManagedAgentNativeSessionCandidate] {
        snapshotURLs.flatMap { snapshotURL -> [ManagedAgentNativeSessionCandidate] in
            guard let nativeSessionID = codexNativeSessionID(fromShellSnapshotURL: snapshotURL),
                  codexShellSnapshot(snapshotURL, matches: observation),
                  let updatedAt = contentUpdatedAt(snapshotURL) else {
                return []
            }
            return codexSessionMetadataMatching(sessionID: nativeSessionID).map { metadata in
                ManagedAgentNativeSessionCandidate(
                    agent: .codex,
                    nativeSessionID: metadata.sessionID,
                    sessionFilePath: metadata.sessionFilePath,
                    cwd: observation.cwd,
                    updatedAt: updatedAt
                )
            }
        }
    }

    func codexShellSnapshotFiles(for observation: ManagedAgentNativeSessionObservationContext) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: codexShellSnapshotsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )) ?? []
        guard urls.isEmpty == false else {
            return []
        }

        let lowerBound = observation.launchStart.addingTimeInterval(-Self.codexSnapshotLaunchTolerance)
        let upperBound = observation.launchStart.addingTimeInterval(Self.codexSnapshotCaptureWindow)

        return urls
            .filter { fileURL in
                guard fileURL.pathExtension == "sh",
                      codexNativeSessionID(fromShellSnapshotURL: fileURL) != nil,
                      let updatedAt = contentUpdatedAt(fileURL),
                      updatedAt >= lowerBound,
                      updatedAt <= upperBound else {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                (contentUpdatedAt(lhs) ?? .distantPast) < (contentUpdatedAt(rhs) ?? .distantPast)
            }
    }

    func codexNativeSessionID(fromShellSnapshotURL fileURL: URL) -> String? {
        let filename = fileURL.lastPathComponent
        guard filename.hasSuffix(".sh") else { return nil }

        let stem = String(filename.dropLast(3))
        let parts = stem.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[1].isEmpty == false,
              parts[1].allSatisfy(\.isNumber) else {
            return nil
        }

        let sessionID = String(parts[0])
        let range = NSRange(sessionID.startIndex..<sessionID.endIndex, in: sessionID)
        guard Self.codexNativeSessionIDPattern.firstMatch(in: sessionID, options: [], range: range) != nil else {
            return nil
        }
        return sessionID.lowercased()
    }

    func codexShellSnapshot(_ fileURL: URL, matches observation: ManagedAgentNativeSessionObservationContext) -> Bool {
        guard let snapshotSessionID = shellSnapshotExportValue("TOASTTY_SESSION_ID", from: fileURL),
              snapshotSessionID == observation.managedSessionID,
              let snapshotPanelID = shellSnapshotExportValue("TOASTTY_PANEL_ID", from: fileURL),
              snapshotPanelID.caseInsensitiveCompare(observation.panelID.uuidString) == .orderedSame else {
            return false
        }
        return true
    }

    func shellSnapshotExportValue(_ key: String, from fileURL: URL) -> String? {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        let prefix = "export \(key)="
        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix(prefix) else { continue }
            return String(line.dropFirst(prefix.count))
        }
        return nil
    }

    func codexSessionMetadataMatching(sessionID: String) -> [(sessionID: String, sessionFilePath: String, cwd: String)] {
        guard let normalizedSessionID = normalizedNonEmpty(sessionID)?.lowercased() else {
            return []
        }
        return jsonlFiles(under: codexSessionsDirectory, filenameContaining: normalizedSessionID)
            .compactMap { fileURL -> (sessionID: String, sessionFilePath: String, cwd: String)? in
                guard let metadata = codexSessionMetadata(from: fileURL),
                      metadata.sessionID.lowercased() == normalizedSessionID else {
                    return nil
                }
                return (
                    sessionID: metadata.sessionID,
                    sessionFilePath: fileURL.path,
                    cwd: metadata.cwd
                )
            }
    }

    func deduplicatedCandidates(
        _ candidates: [ManagedAgentNativeSessionCandidate]
    ) -> [ManagedAgentNativeSessionCandidate] {
        var seenClaimKeys = Set<String>()
        var result: [ManagedAgentNativeSessionCandidate] = []
        for candidate in candidates.sorted(by: { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt {
                return lhs.sessionFilePath < rhs.sessionFilePath
            }
            return lhs.updatedAt < rhs.updatedAt
        }) {
            guard seenClaimKeys.insert(candidate.claimKey).inserted else { continue }
            result.append(candidate)
        }
        return result
    }

    func jsonlFiles(under directoryURL: URL, modifiedAtOrAfter launchStart: Date) -> [URL] {
        jsonlFiles(under: directoryURL).filter { fileURL in
            guard let updatedAt = contentUpdatedAt(fileURL) else {
                return false
            }
            return updatedAt >= launchStart
        }
    }

    func jsonlFiles(under directoryURL: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(atPath: directoryURL.path) else {
            return []
        }

        var urls: [URL] = []
        for case let relativePath as String in enumerator {
            guard relativePath.hasSuffix(".jsonl") else {
                continue
            }
            urls.append(directoryURL.appendingPathComponent(relativePath, isDirectory: false))
        }
        return urls.sorted { lhs, rhs in
            (contentUpdatedAt(lhs) ?? .distantPast) < (contentUpdatedAt(rhs) ?? .distantPast)
        }
    }

    func jsonlFiles(under directoryURL: URL, filenameContaining needle: String) -> [URL] {
        let normalizedNeedle = needle.lowercased()
        guard normalizedNeedle.isEmpty == false,
              let enumerator = FileManager.default.enumerator(atPath: directoryURL.path) else {
            return []
        }

        var urls: [URL] = []
        for case let relativePath as String in enumerator {
            let filename = (relativePath as NSString).lastPathComponent.lowercased()
            guard filename.hasSuffix(".jsonl"),
                  filename.contains(normalizedNeedle) else {
                continue
            }
            urls.append(directoryURL.appendingPathComponent(relativePath, isDirectory: false))
        }
        return urls.sorted { $0.path < $1.path }
    }

    func codexSessionMetadata(from fileURL: URL) -> (sessionID: String, cwd: String, updatedAt: Date)? {
        for object in jsonObjects(fromPrefixOf: fileURL, maxLines: 20) {
            guard object["type"] as? String == "session_meta",
                  let payload = object["payload"] as? [String: Any],
                  let sessionID = normalizedNonEmpty(payload["id"] as? String),
                  let cwd = normalizedPath(payload["cwd"] as? String),
                  let updatedAt = contentUpdatedAt(fileURL) else {
                continue
            }
            return (sessionID, cwd, updatedAt)
        }
        return nil
    }

    func claudeSessionMetadata(from fileURL: URL, cwd: String) -> (sessionID: String, updatedAt: Date)? {
        let fallbackSessionID = normalizedNonEmpty(fileURL.deletingPathExtension().lastPathComponent)
        for object in jsonObjects(fromPrefixOf: fileURL, maxLines: 20) {
            guard let sessionID = normalizedNonEmpty(object["sessionId"] as? String) ?? fallbackSessionID,
                  let updatedAt = contentUpdatedAt(fileURL) else {
                continue
            }
            return (sessionID, updatedAt)
        }
        guard let fallbackSessionID,
              let updatedAt = contentUpdatedAt(fileURL) else {
            return nil
        }
        return (fallbackSessionID, updatedAt)
    }

    func jsonObjects(fromPrefixOf fileURL: URL, maxLines: Int) -> [[String: Any]] {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return []
        }
        defer {
            try? handle.close()
        }

        let data = (try? handle.read(upToCount: 65_536)) ?? Data()
        guard data.isEmpty == false else {
            return []
        }
        let text = String(decoding: data, as: UTF8.self)
        return text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .prefix(maxLines)
            .compactMap { line in
                guard let lineData = String(line).data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    return nil
                }
                return object
            }
    }

    func contentUpdatedAt(_ fileURL: URL) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
            return nil
        }
        let modificationDate = attributes[.modificationDate] as? Date
        let creationDate = attributes[.creationDate] as? Date
        switch (modificationDate, creationDate) {
        case (.some(let modificationDate), .some(let creationDate)):
            return max(modificationDate, creationDate)
        case (.some(let modificationDate), .none):
            return modificationDate
        case (.none, .some(let creationDate)):
            return creationDate
        case (.none, .none):
            return nil
        }
    }

    func claudeProjectDirectoryName(for cwd: String) -> String {
        cwd.replacingOccurrences(of: "/", with: "-")
    }

    func normalizedPath(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let normalized = (expanded as NSString).standardizingPath
        guard normalized.isEmpty == false else { return nil }
        return normalized
    }

    func normalizedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
