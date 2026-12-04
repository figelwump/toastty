import Foundation
import RemoteProtocol

public enum ConversationResnapshotReason: Equatable, Sendable {
    case explicit
    case projectionChanged
    case retentionLost
    case liveBufferOverflow
    case invalidPage
}

public enum ConversationRuntimeDirective: Equatable, Sendable {
    case none
    case fetchREST(cursor: ConversationEventCursor?)
    case resnapshot(reason: ConversationResnapshotReason)
}

public struct ConversationOlderPageRequest: Equatable, Sendable {
    public var connectionGeneration: UInt64
    public var projectionRunID: RemoteProjectionRunID
    public var projectionGeneration: UInt64
    public var beforeSequence: UInt64

    public init(
        connectionGeneration: UInt64,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        beforeSequence: UInt64
    ) {
        self.connectionGeneration = connectionGeneration
        self.projectionRunID = projectionRunID
        self.projectionGeneration = projectionGeneration
        self.beforeSequence = beforeSequence
    }

    public var cursor: ConversationEventBackwardCursor {
        ConversationEventBackwardCursor(
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            beforeSequence: beforeSequence
        )
    }
}

public enum ConversationOlderPageDirective: Equatable, Sendable {
    case none
    case continueLoading(ConversationOlderPageRequest)
    case resnapshot(reason: ConversationResnapshotReason)
}

public enum ConversationRuntimePhase: Equatable, Sendable {
    case idle
    case catchingUp
    case live
    case resnapshotRequired(ConversationResnapshotReason)
    case suspended
}

public actor ConversationRuntime {
    public struct State: Sendable {
        public var conversationID: RemoteConversationID
        public var connectionGeneration: UInt64
        public var projectionRunID: RemoteProjectionRunID?
        public var projectionGeneration: UInt64?
        public var events: [CompatibleConversationEvent]
        /// Receipt time of the last accepted Mac event page in this catch-up.
        public var pageConfirmedAt: Date?
        /// A fresh read after a resnapshot cannot inherit the previous viewport.
        public var resnapshotCount: UInt64 = 0
        public var cursor: ConversationEventCursor?
        public var oldestObservedSequence: UInt64?
        public var latestSequence: UInt64
        public var firstAvailableSequence: UInt64?
        public var historyTruncated: Bool
        public var isLoadingOlder: Bool
        public var phase: ConversationRuntimePhase
        public var composerAuthority: ConversationComposerAuthority
        /// The text of the agent's answer while the agent writes it, from
        /// the Mac's live text messages. It is no part of `events`. It is
        /// in this state so that a reader gets it in order with the
        /// events: the message that names the text's rows comes before
        /// the rows.
        public var liveText: RemoteConversationLiveText.Text?
        public let sendReconciliation: SendReconciliation

        public init(
            conversationID: RemoteConversationID,
            connectionGeneration: UInt64 = 0,
            projectionRunID: RemoteProjectionRunID? = nil,
            projectionGeneration: UInt64? = nil,
            events: [CompatibleConversationEvent] = [],
            cursor: ConversationEventCursor? = nil,
            oldestObservedSequence: UInt64? = nil,
            latestSequence: UInt64 = 0,
            firstAvailableSequence: UInt64? = nil,
            historyTruncated: Bool = false,
            isLoadingOlder: Bool = false,
            phase: ConversationRuntimePhase = .idle,
            composerAuthority: ConversationComposerAuthority = ConversationComposerAuthority(),
            liveText: RemoteConversationLiveText.Text? = nil,
            sendReconciliation: SendReconciliation
        ) {
            self.conversationID = conversationID
            self.connectionGeneration = connectionGeneration
            self.projectionRunID = projectionRunID
            self.projectionGeneration = projectionGeneration
            self.events = events
            self.cursor = cursor
            self.oldestObservedSequence = oldestObservedSequence
            self.latestSequence = latestSequence
            self.firstAvailableSequence = firstAvailableSequence
            self.historyTruncated = historyTruncated
            self.isLoadingOlder = isLoadingOlder
            self.phase = phase
            self.composerAuthority = composerAuthority
            self.liveText = liveText
            self.sendReconciliation = sendReconciliation
        }

        public var reopenHistory: History? {
            guard let cursor, pageConfirmedAt != nil, !events.isEmpty,
                  events.count <= History.maximumEvents,
                  phase == .live || phase == .catchingUp || phase == .suspended else { return nil }
            return History(
                conversationID: conversationID, cursor: cursor, events: events,
                oldestObservedSequence: oldestObservedSequence, firstAvailableSequence: firstAvailableSequence,
                historyTruncated: historyTruncated
            )
        }

        public var hasOlder: Bool {
            guard let oldestObservedSequence,
                  let firstAvailableSequence else {
                return false
            }
            return oldestObservedSequence > firstAvailableSequence
        }
    }

    /// A bounded, confirmed journal window. Input authority, in-flight
    /// pages, live text and send receipts belong to the active runtime.
    public struct History: Sendable {
        public static let maximumEvents = 600

        public let conversationID: RemoteConversationID
        public let cursor: ConversationEventCursor
        fileprivate let events: [CompatibleConversationEvent]
        fileprivate let oldestObservedSequence: UInt64?
        fileprivate let firstAvailableSequence: UInt64?
        fileprivate let historyTruncated: Bool
    }

    public static let maximumBufferedLivePages = 32

    public nonisolated let sendReconciliation: SendReconciliation

    private var state: State
    private let stateStream: RuntimeStateStream<State>
    private var bufferedLivePages: [CompatibleConversationEventPage] = []
    private var catchUpIsResnapshot = false
    private var catchUpID: UInt64?
    private var latestCatchUpID: UInt64 = 0
    private var catchUpRevision: UInt64 = 0
    private var catchUpBoundaryWaiter: (@Sendable () async -> Void)?
    private var projectionRunBeforeResnapshot: RemoteProjectionRunID?
    private var coordinatorComposerSnapshot: CoordinatorComposerSnapshot?
    /// The connection that gave `state.liveText`. A text does not outlive
    /// its connection: the next one gives the text that the agent writes
    /// then.
    private var liveTextGeneration: UInt64 = 0

    public init(
        conversationID: RemoteConversationID,
        sendReconciliation: SendReconciliation? = nil,
        history: History? = nil
    ) {
        let history = history?.conversationID == conversationID ? history : nil
        let sendReconciliation = sendReconciliation ?? SendReconciliation(
            initialProjectionRunID: history?.cursor.projectionRunID
        )
        self.sendReconciliation = sendReconciliation
        let initialState = State(
            conversationID: conversationID,
            projectionRunID: history?.cursor.projectionRunID,
            projectionGeneration: history?.cursor.projectionGeneration,
            events: history?.events ?? [],
            cursor: history?.cursor,
            oldestObservedSequence: history?.oldestObservedSequence,
            latestSequence: history?.cursor.afterSequence ?? 0,
            firstAvailableSequence: history?.firstAvailableSequence,
            historyTruncated: history?.historyTruncated ?? false,
            phase: history == nil ? .idle : .suspended,
            sendReconciliation: sendReconciliation
        )
        state = initialState
        stateStream = RuntimeStateStream(initialState)
    }

    /// A deterministic suspension seam for testing replacement during reduction.
    func setCatchUpBoundaryWaiter(_ waiter: (@Sendable () async -> Void)?) {
        catchUpBoundaryWaiter = waiter
    }

    public func currentState() -> State {
        state
    }

    public func states() async -> AsyncStream<State> {
        await stateStream.states()
    }

    /// Replaces the coordinator-owned composer source. Conversation journal
    /// status events never call this path and therefore cannot authorize input.
    func applyComposerSnapshot(_ snapshot: CoordinatorComposerSnapshot) async {
        coordinatorComposerSnapshot = snapshot
        recomputeComposerAuthority()
        await publish()
    }

    func invalidateComposerAuthority(
        _ failure: ConversationSendGateFailure = .coordinatorNotLive
    ) async {
        coordinatorComposerSnapshot = nil
        state.composerAuthority = ConversationComposerAuthority(
            gateFailure: failure
        )
        await publish()
    }

    /// Opens a REST boundary. Live pages for this conversation are buffered
    /// until REST has filled the boundary, including reconnect catch-ups after
    /// the initial subscription handoff.
    @discardableResult
    public func beginCatchUp(
        connectionGeneration: UInt64,
        resnapshot: Bool = false,
        catchUpID: UInt64? = nil
    ) async -> Bool {
        guard !Task.isCancelled, connectionGeneration >= state.connectionGeneration else { return false }
        if let catchUpID {
            guard catchUpID >= latestCatchUpID else { return false }
            latestCatchUpID = catchUpID
        }
        self.catchUpID = catchUpID
        catchUpRevision &+= 1
        let revision = catchUpRevision
        if connectionGeneration > state.connectionGeneration {
            // Buffered frames belong to the connection that received them.
            // Never carry them across a generation boundary.
            bufferedLivePages.removeAll(keepingCapacity: true)
            if liveTextGeneration < connectionGeneration { state.liveText = nil }
        }
        state.connectionGeneration = connectionGeneration
        state.isLoadingOlder = false
        state.pageConfirmedAt = nil
        catchUpIsResnapshot = resnapshot
        if resnapshot {
            state.resnapshotCount &+= 1
            projectionRunBeforeResnapshot = state.projectionRunID
            resetProjection()
            bufferedLivePages.removeAll(keepingCapacity: true)
        }
        state.phase = .catchingUp
        await publish()
        return isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID)
    }

    /// Applies one REST page and returns the coordinator's next action.
    /// This method performs no I/O and owns no retry policy.
    @discardableResult
    public func applyREST(
        _ page: CompatibleConversationEventPage,
        connectionGeneration: UInt64,
        catchUpID: UInt64? = nil
    ) async -> ConversationRuntimeDirective {
        let revision = catchUpRevision
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        guard state.phase == .catchingUp else { return .none }
        guard page.conversationID == state.conversationID else {
            return await requireResnapshot(.invalidPage, connectionGeneration: connectionGeneration)
        }

        let adoption = establishOrValidateProjection(for: page)
        switch adoption {
        case .projectionChanged:
            return await requireResnapshot(.projectionChanged, connectionGeneration: connectionGeneration)
        case .retentionLost:
            return await requireResnapshot(.retentionLost, connectionGeneration: connectionGeneration)
        case .invalid:
            return await requireResnapshot(.invalidPage, connectionGeneration: connectionGeneration)
        case .valid(let adoptedRun):
            if let adoptedRun, projectionRunBeforeResnapshot != adoptedRun {
                await sendReconciliation.projectionDidChange(to: adoptedRun)
                guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
            }
            projectionRunBeforeResnapshot = nil
        }

        if let firstSequence = page.events.first?.sequence {
            state.oldestObservedSequence = min(
                state.oldestObservedSequence ?? firstSequence,
                firstSequence
            )
        }

        let applied = applyContiguousEvents(page.events)
        dropUnnamedLiveText(afterREST: applied.acceptedEvents)
        if applied.hasGap {
            await observeAndPublish(applied.acceptedEvents)
            guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
            return .fetchREST(cursor: state.cursor)
        }
        updatePageMetadata(page)
        await sendReconciliation.observe(applied.acceptedEvents)
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }

        let bufferedDirective = await drainBufferedLivePages(
            revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID
        )
        if case .resnapshot = bufferedDirective { return bufferedDirective }
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        await publish()
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        if bufferedDirective != .none {
            return bufferedDirective
        }
        if observedSequence < state.latestSequence {
            return .fetchREST(cursor: state.cursor)
        }
        return .none
    }

    /// Applies the retained tail loaded after the stream subscription opens.
    /// The tail establishes the live cursor without downloading the full
    /// retained journal; buffered stream pages are then drained or repaired by
    /// the existing forward catch-up path.
    @discardableResult
    public func applyRESTTail(
        _ page: CompatibleConversationEventPage,
        connectionGeneration: UInt64,
        catchUpID: UInt64? = nil
    ) async -> ConversationRuntimeDirective {
        let revision = catchUpRevision
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        guard state.phase == .catchingUp else { return .none }
        guard page.conversationID == state.conversationID else {
            return await requireResnapshot(.invalidPage, connectionGeneration: connectionGeneration)
        }

        if let runID = state.projectionRunID {
            guard runID == page.projectionRunID,
                  state.projectionGeneration == page.projectionGeneration else {
                return await requireResnapshot(
                    .projectionChanged,
                    connectionGeneration: connectionGeneration
                )
            }
        } else {
            guard establishTailProjection(for: page) else {
                return await requireResnapshot(.invalidPage, connectionGeneration: connectionGeneration)
            }
            if projectionRunBeforeResnapshot != page.projectionRunID {
                await sendReconciliation.projectionDidChange(to: page.projectionRunID)
                guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
            }
            projectionRunBeforeResnapshot = nil
        }

        guard validateContiguousPageEvents(page.events) else {
            return await requireResnapshot(.invalidPage, connectionGeneration: connectionGeneration)
        }

        if let firstSequence = page.events.first?.sequence {
            if state.cursor == nil {
                state.cursor = ConversationEventCursor(
                    projectionRunID: page.projectionRunID,
                    projectionGeneration: page.projectionGeneration,
                    afterSequence: firstSequence - 1
                )
            }
            state.oldestObservedSequence = min(
                state.oldestObservedSequence ?? firstSequence,
                firstSequence
            )
        }

        let applied = applyContiguousEvents(page.events)
        dropUnnamedLiveText(afterREST: applied.acceptedEvents)
        if applied.hasGap {
            let directive = await bufferLivePage(page, connectionGeneration: connectionGeneration)
            if case .resnapshot = directive { return directive }
            guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
            await observeAndPublish(applied.acceptedEvents)
            guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
            if directive != .none { return directive }
            return .fetchREST(cursor: state.cursor)
        }
        updatePageMetadata(page)
        await sendReconciliation.observe(applied.acceptedEvents)
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }

        let bufferedDirective = await drainBufferedLivePages(
            revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID
        )
        if case .resnapshot = bufferedDirective { return bufferedDirective }
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        await publish()
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        if bufferedDirective != .none { return bufferedDirective }
        if observedSequence < state.latestSequence {
            return .fetchREST(cursor: state.cursor)
        }
        return .none
    }

    /// Applies a live page immediately only outside a REST boundary. A gap
    /// keeps the triggering page buffered so a REST fetch can fill it.
    @discardableResult
    public func applyLive(
        _ page: CompatibleConversationEventPage,
        connectionGeneration: UInt64
    ) async -> ConversationRuntimeDirective {
        let revision = catchUpRevision
        let catchUpID = self.catchUpID
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        guard page.conversationID == state.conversationID else { return .none }

        if let runID = state.projectionRunID,
           runID != page.projectionRunID || state.projectionGeneration != page.projectionGeneration {
            return await requireResnapshot(.projectionChanged, connectionGeneration: connectionGeneration)
        }

        if state.phase == .catchingUp || state.projectionRunID == nil {
            return await bufferLivePage(page, connectionGeneration: connectionGeneration)
        }
        guard state.phase == .live else { return .none }

        switch retentionDisposition(for: page) {
        case .lost:
            return await requireResnapshot(.retentionLost, connectionGeneration: connectionGeneration)
        case .invalid:
            return await requireResnapshot(.invalidPage, connectionGeneration: connectionGeneration)
        case .valid:
            break
        }

        let applied = applyContiguousEvents(page.events)
        if applied.hasGap {
            let directive = await bufferLivePage(page, connectionGeneration: connectionGeneration)
            if case .none = directive {
                guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
                state.phase = .catchingUp
                await publish()
                return .fetchREST(cursor: state.cursor)
            }
            return directive
        }

        updatePageMetadata(page)
        await sendReconciliation.observe(applied.acceptedEvents)
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
        if observedSequence < page.latestSequence {
            state.phase = .catchingUp
            await publish()
            return .fetchREST(cursor: state.cursor)
        }
        await publish()
        return .none
    }

    /// Takes the text that the agent writes now, or `nil` when it has
    /// none. Latest wins. The text is independent of the events' catch-up:
    /// it is state of the connection, not of a sequence.
    public func applyLiveText(
        _ text: RemoteConversationLiveText.Text?,
        connectionGeneration: UInt64
    ) async {
        guard connectionGeneration >= state.connectionGeneration,
              connectionGeneration >= liveTextGeneration else { return }
        liveTextGeneration = connectionGeneration
        guard state.liveText != text else { return }
        state.liveText = text
        await publish()
    }

    /// Events that came by REST can hold the row of the live text, and
    /// only a live text message says which row that is. The stream gives
    /// that message before the row, but a REST answer can come before
    /// both. So a text that names no row leaves when REST brings events.
    /// The text's next message has the whole text again, with its rows if
    /// it went to the conversation, so nothing is lost and nothing shows
    /// twice.
    private func dropUnnamedLiveText(afterREST events: [CompatibleConversationEvent]) {
        guard events.isEmpty == false, state.liveText?.isInConversation == false else { return }
        state.liveText = nil
    }

    /// The connection ended: its live text ends with it.
    public func dropLiveText() async {
        guard state.liveText != nil else { return }
        state.liveText = nil
        await publish()
    }

    /// Completes a catch-up only when every retained sequence through the
    /// latest advertised sequence has been observed.
    @discardableResult
    public func finishCatchUp(
        connectionGeneration: UInt64,
        catchUpID: UInt64? = nil
    ) async -> Bool {
        let revision = catchUpRevision
        guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return false }
        guard state.phase == .catchingUp, bufferedLivePages.isEmpty else { return false }
        guard observedSequence >= state.latestSequence else { return false }

        state.phase = .live
        if catchUpIsResnapshot,
           let runID = state.projectionRunID {
            await sendReconciliation.completedResnapshot(
                projectionRunID: runID,
                latestSequence: state.latestSequence,
                observedThroughSequence: observedSequence
            )
            guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return false }
        }
        catchUpIsResnapshot = false
        await publish()
        return isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID)
    }

    /// Begins one user-driven retained-history page. The returned request is
    /// tagged with both connection and projection identity so a response from
    /// a dismissed, reconnected, or rebuilt conversation cannot be applied.
    @discardableResult
    public func beginLoadingOlder(
        connectionGeneration: UInt64
    ) async -> ConversationOlderPageRequest? {
        guard connectionGeneration == state.connectionGeneration,
              state.phase == .live,
              state.isLoadingOlder == false,
              state.hasOlder,
              let projectionRunID = state.projectionRunID,
              let projectionGeneration = state.projectionGeneration,
              let beforeSequence = state.oldestObservedSequence else {
            return nil
        }
        state.isLoadingOlder = true
        await publish()
        return ConversationOlderPageRequest(
            connectionGeneration: connectionGeneration,
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            beforeSequence: beforeSequence
        )
    }

    @discardableResult
    public func applyOlderREST(
        _ page: CompatibleConversationEventPage,
        request: ConversationOlderPageRequest
    ) async -> ConversationOlderPageDirective {
        guard request.connectionGeneration == state.connectionGeneration,
              request.projectionRunID == state.projectionRunID,
              request.projectionGeneration == state.projectionGeneration,
              request.beforeSequence == state.oldestObservedSequence,
              state.isLoadingOlder else {
            return .none
        }
        guard page.conversationID == state.conversationID else {
            state.isLoadingOlder = false
            return await olderResnapshot(.invalidPage)
        }
        guard page.projectionRunID == request.projectionRunID,
              page.projectionGeneration == request.projectionGeneration else {
            state.isLoadingOlder = false
            return await olderResnapshot(.projectionChanged)
        }
        guard validateContiguousPageEvents(page.events),
              page.events.allSatisfy({ $0.sequence < request.beforeSequence }) else {
            state.isLoadingOlder = false
            return await olderResnapshot(.invalidPage)
        }
        if let lastSequence = page.events.last?.sequence {
            let (expectedBoundary, overflow) = lastSequence.addingReportingOverflow(1)
            guard overflow == false, expectedBoundary == request.beforeSequence else {
                state.isLoadingOlder = false
                return await olderResnapshot(.invalidPage)
            }
        } else if let firstAvailableSequence = page.firstAvailableSequence,
                  request.beforeSequence > firstAvailableSequence {
            state.isLoadingOlder = false
            return await olderResnapshot(.invalidPage)
        }

        updatePageMetadata(page)
        let renderedEvents = page.events.filter { event in
            if case .unknown = event { return false }
            return true
        }
        if renderedEvents.isEmpty == false {
            state.events.insert(contentsOf: renderedEvents, at: 0)
        }
        if let firstSequence = page.events.first?.sequence {
            state.oldestObservedSequence = firstSequence
        } else if let firstAvailableSequence = state.firstAvailableSequence,
                  request.beforeSequence <= firstAvailableSequence {
            state.oldestObservedSequence = request.beforeSequence
        }
        await sendReconciliation.observe(page.events)

        if renderedEvents.isEmpty,
           page.events.isEmpty == false,
           state.hasOlder,
           let nextBeforeSequence = state.oldestObservedSequence {
            let next = ConversationOlderPageRequest(
                connectionGeneration: request.connectionGeneration,
                projectionRunID: request.projectionRunID,
                projectionGeneration: request.projectionGeneration,
                beforeSequence: nextBeforeSequence
            )
            await publish()
            return .continueLoading(next)
        }

        state.isLoadingOlder = false
        await publish()
        return .none
    }

    @discardableResult
    public func finishLoadingOlder(
        request: ConversationOlderPageRequest
    ) async -> Bool {
        guard request.connectionGeneration == state.connectionGeneration,
              request.projectionRunID == state.projectionRunID,
              request.projectionGeneration == state.projectionGeneration,
              state.isLoadingOlder else {
            return false
        }
        state.isLoadingOlder = false
        await publish()
        return true
    }

    @discardableResult
    public func requireResnapshot(
        _ reason: ConversationResnapshotReason = .explicit,
        connectionGeneration: UInt64,
        catchUpID: UInt64? = nil
    ) async -> ConversationRuntimeDirective {
        guard !Task.isCancelled, connectionGeneration == state.connectionGeneration,
              catchUpID == nil || catchUpID == self.catchUpID else { return .none }
        catchUpRevision &+= 1
        bufferedLivePages.removeAll(keepingCapacity: true)
        state.isLoadingOlder = false
        state.phase = .resnapshotRequired(reason)
        await publish()
        return .resnapshot(reason: reason)
    }

    @discardableResult
    public func suspend(connectionGeneration: UInt64, endingVisit: Bool = false) async -> Bool {
        guard connectionGeneration >= state.connectionGeneration else { return false }
        catchUpRevision &+= 1
        state.connectionGeneration = connectionGeneration
        state.phase = .suspended
        if endingVisit { state.resnapshotCount = 0 }
        state.isLoadingOlder = false
        state.liveText = nil
        bufferedLivePages.removeAll(keepingCapacity: true)
        await publish()
        return true
    }

    private enum ProjectionDisposition {
        /// Contains the newly adopted run, or nil for an already established run.
        case valid(adoptedRun: RemoteProjectionRunID?)
        case projectionChanged
        case retentionLost
        case invalid
    }

    private enum RetentionDisposition {
        case valid
        case lost
        case invalid
    }

    private struct AppliedEvents {
        var acceptedEvents: [CompatibleConversationEvent]
        var hasGap: Bool
    }

    private var observedSequence: UInt64 {
        state.cursor?.afterSequence ?? 0
    }

    private func establishOrValidateProjection(
        for page: CompatibleConversationEventPage
    ) -> ProjectionDisposition {
        if let runID = state.projectionRunID {
            guard runID == page.projectionRunID,
                  state.projectionGeneration == page.projectionGeneration else {
                return .projectionChanged
            }
            switch retentionDisposition(for: page) {
            case .valid: return .valid(adoptedRun: nil)
            case .lost: return .retentionLost
            case .invalid: return .invalid
            }
        }

        let baseline: UInt64
        if page.historyTruncated {
            guard let firstAvailableSequence = page.firstAvailableSequence,
                  firstAvailableSequence > 0 else {
                return .invalid
            }
            baseline = firstAvailableSequence - 1
        } else {
            baseline = 0
        }
        guard baseline <= page.latestSequence else { return .invalid }

        state.projectionRunID = page.projectionRunID
        state.projectionGeneration = page.projectionGeneration
        state.cursor = ConversationEventCursor(
            projectionRunID: page.projectionRunID,
            projectionGeneration: page.projectionGeneration,
            afterSequence: baseline
        )
        state.latestSequence = page.latestSequence
        state.firstAvailableSequence = page.firstAvailableSequence
        state.historyTruncated = page.historyTruncated
        return .valid(adoptedRun: page.projectionRunID)
    }

    private func establishTailProjection(
        for page: CompatibleConversationEventPage
    ) -> Bool {
        guard validateContiguousPageEvents(page.events) else { return false }
        let baseline: UInt64
        if let firstSequence = page.events.first?.sequence,
           let lastSequence = page.events.last?.sequence {
            guard firstSequence > 0,
                  lastSequence == page.latestSequence,
                  page.firstAvailableSequence.map({ $0 > 0 && $0 <= firstSequence }) ?? true else {
                return false
            }
            baseline = firstSequence - 1
            state.oldestObservedSequence = firstSequence
        } else {
            guard page.latestSequence == 0 else { return false }
            baseline = 0
            state.oldestObservedSequence = nil
        }

        state.projectionRunID = page.projectionRunID
        state.projectionGeneration = page.projectionGeneration
        state.cursor = ConversationEventCursor(
            projectionRunID: page.projectionRunID,
            projectionGeneration: page.projectionGeneration,
            afterSequence: baseline
        )
        state.latestSequence = page.latestSequence
        state.firstAvailableSequence = page.firstAvailableSequence
        state.historyTruncated = page.historyTruncated
        return true
    }

    private func retentionDisposition(
        for page: CompatibleConversationEventPage
    ) -> RetentionDisposition {
        guard page.historyTruncated else { return .valid }
        guard let firstAvailableSequence = page.firstAvailableSequence,
              firstAvailableSequence > 0 else {
            return .invalid
        }
        let (nextSequence, overflow) = observedSequence.addingReportingOverflow(1)
        if overflow { return .valid }
        return nextSequence < firstAvailableSequence ? .lost : .valid
    }

    private func applyContiguousEvents(
        _ events: [CompatibleConversationEvent]
    ) -> AppliedEvents {
        var acceptedEvents: [CompatibleConversationEvent] = []
        for event in events {
            guard event.conversationID == state.conversationID else {
                return AppliedEvents(acceptedEvents: acceptedEvents, hasGap: true)
            }
            if event.sequence <= observedSequence {
                continue
            }
            let (expectedSequence, overflow) = observedSequence.addingReportingOverflow(1)
            guard overflow == false, event.sequence == expectedSequence else {
                return AppliedEvents(acceptedEvents: acceptedEvents, hasGap: true)
            }

            state.cursor?.afterSequence = event.sequence
            acceptedEvents.append(event)
            if case .unknown = event {
                continue
            }
            state.events.append(event)
        }
        return AppliedEvents(acceptedEvents: acceptedEvents, hasGap: false)
    }

    private func updatePageMetadata(_ page: CompatibleConversationEventPage) {
        state.pageConfirmedAt = Date()
        state.latestSequence = max(state.latestSequence, page.latestSequence)
        if let firstAvailableSequence = page.firstAvailableSequence {
            state.firstAvailableSequence = max(
                state.firstAvailableSequence ?? firstAvailableSequence,
                firstAvailableSequence
            )
        }
        state.historyTruncated = state.historyTruncated || page.historyTruncated
    }

    private func validateContiguousPageEvents(
        _ events: [CompatibleConversationEvent]
    ) -> Bool {
        var previousSequence: UInt64?
        for event in events {
            guard event.conversationID == state.conversationID,
                  event.sequence > 0 else {
                return false
            }
            if let previousSequence {
                let (expectedSequence, overflow) = previousSequence.addingReportingOverflow(1)
                guard overflow == false, event.sequence == expectedSequence else {
                    return false
                }
            }
            previousSequence = event.sequence
        }
        return true
    }

    private func bufferLivePage(
        _ page: CompatibleConversationEventPage,
        connectionGeneration: UInt64
    ) async -> ConversationRuntimeDirective {
        guard bufferedLivePages.count < Self.maximumBufferedLivePages else {
            return await requireResnapshot(
                .liveBufferOverflow,
                connectionGeneration: connectionGeneration
            )
        }
        bufferedLivePages.append(page)
        return .none
    }

    private func drainBufferedLivePages(
        revision: UInt64,
        connectionGeneration: UInt64,
        catchUpID: UInt64?
    ) async -> ConversationRuntimeDirective {
        while let page = bufferedLivePages.first {
            guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
            guard page.conversationID == state.conversationID else {
                return await requireResnapshot(
                    .invalidPage,
                    connectionGeneration: state.connectionGeneration
                )
            }
            guard page.projectionRunID == state.projectionRunID,
                  page.projectionGeneration == state.projectionGeneration else {
                return await requireResnapshot(
                    .projectionChanged,
                    connectionGeneration: state.connectionGeneration
                )
            }
            switch retentionDisposition(for: page) {
            case .lost:
                return await requireResnapshot(
                    .retentionLost,
                    connectionGeneration: state.connectionGeneration
                )
            case .invalid:
                return await requireResnapshot(
                    .invalidPage,
                    connectionGeneration: state.connectionGeneration
                )
            case .valid:
                break
            }

            let applied = applyContiguousEvents(page.events)
            await sendReconciliation.observe(applied.acceptedEvents)
            await catchUpBoundaryWaiter?()
            guard isCurrentCatchUp(revision: revision, connectionGeneration: connectionGeneration, catchUpID: catchUpID) else { return .none }
            if applied.hasGap {
                return .fetchREST(cursor: state.cursor)
            }
            updatePageMetadata(page)
            bufferedLivePages.removeFirst()
            if observedSequence < page.latestSequence {
                return .fetchREST(cursor: state.cursor)
            }
        }
        return .none
    }

    /// Operation identity rejects queued old calls; revision rejects continuations
    /// that resume after a new REST boundary or suspension reset the projection.
    private func isCurrentCatchUp(
        revision: UInt64,
        connectionGeneration: UInt64,
        catchUpID: UInt64?
    ) -> Bool {
        !Task.isCancelled
            && revision == catchUpRevision
            && connectionGeneration == state.connectionGeneration
            && catchUpID == self.catchUpID
    }

    private func resetProjection() {
        state.projectionRunID = nil
        state.projectionGeneration = nil
        state.events.removeAll(keepingCapacity: true)
        state.cursor = nil
        state.oldestObservedSequence = nil
        state.latestSequence = 0
        state.firstAvailableSequence = nil
        state.historyTruncated = false
        state.isLoadingOlder = false
    }

    private func olderResnapshot(
        _ reason: ConversationResnapshotReason
    ) async -> ConversationOlderPageDirective {
        catchUpRevision &+= 1
        bufferedLivePages.removeAll(keepingCapacity: true)
        state.phase = .resnapshotRequired(reason)
        state.isLoadingOlder = false
        await publish()
        return .resnapshot(reason: reason)
    }

    private func observeAndPublish(_ events: [CompatibleConversationEvent]) async {
        await sendReconciliation.observe(events)
        await publish()
    }

    private func publish() async {
        recomputeComposerAuthority()
        await stateStream.yield(state)
    }

    private func recomputeComposerAuthority() {
        guard let source = coordinatorComposerSnapshot else { return }
        guard source.coordinatorIsLive else {
            state.composerAuthority = ConversationComposerAuthority(
                inputAvailability: source.inputAvailability,
                gateFailure: .coordinatorNotLive,
                inputControl: source.inputControl
            )
            return
        }
        guard source.hasDeviceSendScope else {
            state.composerAuthority = ConversationComposerAuthority(
                inputAvailability: source.inputAvailability,
                gateFailure: .deviceSendScopeDenied,
                inputControl: source.inputControl
            )
            return
        }
        if let gateFailure = source.gateFailure {
            state.composerAuthority = ConversationComposerAuthority(
                inputAvailability: source.inputAvailability,
                gateFailure: gateFailure,
                inputControl: source.inputControl
            )
            return
        }
        guard let stamp = source.stamp,
              let inputAvailability = source.inputAvailability,
              Self.stampIsCurrent(stamp, availability: inputAvailability, inputControl: source.inputControl) else {
            state.composerAuthority = ConversationComposerAuthority(
                inputAvailability: source.inputAvailability,
                gateFailure: .inputUnavailable,
                inputControl: source.inputControl
            )
            return
        }
        guard state.phase == .live else {
            state.composerAuthority = ConversationComposerAuthority(
                stamp: stamp,
                inputAvailability: inputAvailability,
                gateFailure: .conversationNotLive,
                inputControl: source.inputControl
            )
            return
        }
        guard state.connectionGeneration == stamp.connectionGeneration,
              state.projectionRunID == stamp.projectionRunID,
              state.projectionGeneration == stamp.projectionGeneration,
              observedSequence >= stamp.latestSequence else {
            state.composerAuthority = ConversationComposerAuthority(
                stamp: stamp,
                inputAvailability: inputAvailability,
                gateFailure: .transcriptNotCaughtUp,
                inputControl: source.inputControl
            )
            return
        }
        state.composerAuthority = ConversationComposerAuthority(
            stamp: stamp,
            inputAvailability: inputAvailability,
            inputControl: source.inputControl
        )
    }

    /// A prompt stamp must name the open prompt; a working-turn stamp must
    /// name the running turn the host still accepts queued input for.
    static func stampIsCurrent(
        _ stamp: ConversationComposerStamp,
        availability: CompatibleInputAvailability,
        inputControl: RemoteConversationInputControl?
    ) -> Bool {
        switch stamp.deliveryMode {
        case .prompt:
            guard case .openPrompt(let epoch) = availability else { return false }
            return epoch == stamp.inputEpoch
        case .queue, .steer:
            guard let inputControl, inputControl.canQueue,
                  let turnEpoch = inputControl.turnEpoch else { return false }
            return turnEpoch == stamp.inputEpoch
        }
    }
}
