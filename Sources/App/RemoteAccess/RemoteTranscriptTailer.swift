import CoreState
import CryptoKit
import Foundation
import RemoteProtocol

/// Tails one provider transcript for the conversation projection.
///
/// Reads the whole file from the start on first poll (the projection
/// deduplicates by fingerprint, so full re-reads are idempotent), then follows
/// appended bytes, buffering partial lines. When the file is replaced or
/// truncated (identity change or shrink), it stops and reports
/// `fileReplaced` — the owner forces a projection resnapshot and starts a
/// fresh tailer rather than guessing at offsets.
@MainActor
final class RemoteTranscriptTailer {
    enum Event: Sendable {
        /// `linkedFileReferences` are extracted here, off the main actor,
        /// because deriving them parses every assistant message as Markdown.
        case observations([ProviderTranscriptObservation], linkedFileReferences: [String])
        /// A previously unavailable file can now be read. Its history must
        /// not be mistaken for live output after an empty initial page.
        case initialReadStarted
        case verifiedPageAvailable
        /// The file is not readable yet. Keep polling without leaving the
        /// chat loading or withholding its live session controls.
        case initialReadUnavailable
        /// All complete records present at the first successful poll have
        /// reached the owner. Later appends do not delay this boundary.
        case initialReadComplete
        case fileReplaced
    }

    private(set) var id = UUID()
    let conversationID: RemoteConversationID
    let fileURL: URL
    let provider: AgentKind

    private let pollIntervalNanoseconds: UInt64
    private let makeParser: @Sendable () -> any ProviderTranscriptLineParser
    private let onEvent: @MainActor (RemoteConversationID, Event) -> Void
    private let pageCache: CoordinatorTranscriptPageCache?
    private let currentPage: @MainActor () -> CoordinatorTranscriptPage?
    private(set) var verifiedPage: CoordinatorTranscriptPage?
    private var task: Task<Void, Never>?
    private(set) var isReadingInitialContent = true
    /// The file is read to its end. False also while it cannot be read.
    private(set) var hasReadInitialContent = false

    init(
        conversationID: RemoteConversationID,
        fileURL: URL,
        provider: AgentKind,
        makeParser: @escaping @Sendable () -> any ProviderTranscriptLineParser,
        pollIntervalNanoseconds: UInt64 = 500_000_000,
        pageCache: CoordinatorTranscriptPageCache? = nil,
        currentPage: @escaping @MainActor () -> CoordinatorTranscriptPage? = { nil },
        onEvent: @escaping @MainActor (RemoteConversationID, Event) -> Void
    ) {
        self.conversationID = conversationID
        self.fileURL = fileURL
        self.provider = provider
        self.makeParser = makeParser
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.pageCache = pageCache
        self.currentPage = currentPage
        self.onEvent = onEvent
    }

    func start() {
        guard task == nil else { return }
        isReadingInitialContent = true
        let conversationID = conversationID
        let fileURL = fileURL
        let pollInterval = pollIntervalNanoseconds
        // A batch already queued for the main actor when the owner stops this
        // tailer must not reach a projection that has moved on: it would
        // restore events, and file-link grants, from the abandoned transcript.
        let onEvent: @MainActor (RemoteConversationID, Event) -> Void = { [weak self, onEvent] id, event in
            guard let self, self.task != nil else { return }
            switch event {
            case .initialReadStarted:
                self.id = UUID()
                self.isReadingInitialContent = true
            case .initialReadComplete, .initialReadUnavailable:
                self.verifiedPage = nil
                self.isReadingInitialContent = false
                if case .initialReadComplete = event { self.hasReadInitialContent = true }
            case .observations, .fileReplaced, .verifiedPageAvailable:
                break
            }
            onEvent(id, event)
        }
        let pageCache = pageCache
        let currentPage = currentPage
        let showPage: @MainActor @Sendable (CoordinatorTranscriptPage) -> Void = { [weak self] page in
            guard let self, self.task != nil, self.isReadingInitialContent else { return }
            self.verifiedPage = page
            self.onEvent(conversationID, .verifiedPageAvailable)
        }
        let makeParser = makeParser
        let provider = provider
        ToasttyLog.info(
            "Started remote transcript tailer",
            category: .automation,
            metadata: Self.lifecycleLogMetadata(conversationID: conversationID, provider: provider)
        )

        task = Task.detached(priority: .utility) {
            let startedAt = Date()
            var parser = makeParser()
            var digest = SHA256()
            // A panel can have hook events or an older file's events in its
            // projection. Only cache rows actually observed in this file.
            var fileEventIDs: Set<String> = []
            // The messages with cards, which the cache keeps from the whole file.
            var fileCardMessageIDs: Set<String> = []
            var offset: UInt64 = 0
            var identity: FileIdentity?
            var remainder = Data()
            var initialReadCompleted = false
            var initialReadStarted = false
            var initialReadUnavailable = false
            let readChunkSize = 256 * 1024
            let maximumBufferedLineBytes = 8 * 1024 * 1024
            let observationBatchSize = 200

            while Task.isCancelled == false {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
                    if initialReadCompleted == false, initialReadUnavailable == false {
                        initialReadUnavailable = true
                        initialReadStarted = false
                        await onEvent(conversationID, .initialReadUnavailable)
                    }
                    try? await Task.sleep(nanoseconds: pollInterval)
                    continue
                }
                let currentIdentity = FileIdentity(attributes: attributes)
                let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0

                if let knownIdentity = identity, knownIdentity != currentIdentity || size < offset {
                    ToasttyLog.info(
                        "Remote transcript tailer saw its file replaced",
                        category: .automation,
                        metadata: Self.lifecycleLogMetadata(
                            conversationID: conversationID, provider: provider, byteCount: offset)
                    )
                    await onEvent(conversationID, .fileReplaced)
                    return
                }
                identity = currentIdentity

                if size > offset,
                   let handle = try? FileHandle(forReadingFrom: fileURL) {
                    defer { try? handle.close() }
                    if initialReadCompleted == false, initialReadStarted == false {
                        initialReadStarted = true
                        initialReadUnavailable = false
                        await onEvent(conversationID, .initialReadStarted)
                        if offset == 0, let page = pageCache?.read(
                            from: handle, path: fileURL.path, conversationID: conversationID, provider: provider
                        ) {
                            await showPage(page)
                        }
                    }
                    try? handle.seek(toOffset: offset)
                    while offset < size, Task.isCancelled == false {
                        let data: Data
                        do {
                            data = try handle.read(upToCount: readChunkSize) ?? Data()
                        } catch {
                            ToasttyLog.warning(
                                "Failed to read remote transcript chunk",
                                category: .automation,
                                metadata: Self.readFailureLogMetadata(provider: provider)
                            )
                            if initialReadCompleted == false {
                                initialReadUnavailable = true
                                initialReadStarted = false
                                await onEvent(conversationID, .initialReadUnavailable)
                            }
                            break
                        }
                        guard data.isEmpty == false else { break }
                        if pageCache != nil { digest.update(data: data) }
                        offset += UInt64(data.count)
                        remainder.append(data)

                        var observations: [ProviderTranscriptObservation] = []
                        var consumedThrough = remainder.startIndex
                        while let newlineIndex = remainder[consumedThrough...].firstIndex(of: UInt8(ascii: "\n")) {
                            let lineData = remainder[consumedThrough..<newlineIndex]
                            consumedThrough = remainder.index(after: newlineIndex)
                            guard let line = String(data: lineData, encoding: .utf8) else { continue }
                            let parsed = parser.parseLine(line)
                            if pageCache != nil {
                                Self.rememberFileEvents(parsed, provider: provider, in: &fileEventIDs, cards: &fileCardMessageIDs)
                            }
                            observations.append(contentsOf: parsed)
                            if observations.count >= observationBatchSize {
                                await onEvent(conversationID, Self.observationsEvent(observations))
                                observations.removeAll(keepingCapacity: true)
                            }
                        }
                        if consumedThrough > remainder.startIndex {
                            remainder.removeSubrange(remainder.startIndex..<consumedThrough)
                        }
                        if observations.isEmpty == false {
                            await onEvent(conversationID, Self.observationsEvent(observations))
                        }

                        // A compaction can repeat many old records. Keep the
                        // confirmed IDs of the real newest page across those
                        // duplicates, instead of taking the last N records.
                        if fileEventIDs.count > 2 * RemoteConversationProjectionStore.defaultPageLimit,
                           let page = await currentPage() {
                            fileEventIDs.formIntersection(page.events.events.map(\.eventID))
                        }

                        if remainder.count > maximumBufferedLineBytes {
                            ToasttyLog.warning(
                                "Discarding oversized remote transcript record",
                                category: .automation,
                                metadata: Self.oversizedRecordLogMetadata(
                                    provider: provider,
                                    byteCount: remainder.count
                                )
                            )
                            remainder.removeAll(keepingCapacity: true)
                        }
                    }

                    // JSONL writers normally append a newline, but a complete
                    // final JSON object is still a valid record at EOF. Flush
                    // it once it is syntactically complete; genuinely partial
                    // writes remain buffered for the next poll.
                    if remainder.isEmpty == false,
                       (try? JSONSerialization.jsonObject(with: remainder)) != nil,
                       let line = String(data: remainder, encoding: .utf8) {
                        remainder.removeAll(keepingCapacity: true)
                        let observations = parser.parseLine(line)
                        if pageCache != nil {
                            Self.rememberFileEvents(observations, provider: provider, in: &fileEventIDs, cards: &fileCardMessageIDs)
                        }
                        if observations.isEmpty == false {
                            await onEvent(conversationID, Self.observationsEvent(observations))
                        }
                    }
                    if let pageCache, offset >= size, remainder.isEmpty, !Task.isCancelled,
                       var page = await currentPage() {
                        page.events.events.removeAll { !fileEventIDs.contains($0.eventID) }
                        page.cardMessages.removeAll { !fileCardMessageIDs.contains($0.eventID) }
                        pageCache.save(page, for: handle, path: fileURL.path, provider: provider, length: offset, digest: digest)
                    }
                } else if size > offset, initialReadCompleted == false, initialReadUnavailable == false {
                    initialReadUnavailable = true
                    initialReadStarted = false
                    await onEvent(conversationID, .initialReadUnavailable)
                }

                if initialReadCompleted == false, offset >= size, Task.isCancelled == false {
                    initialReadCompleted = true
                    var metadata = Self.lifecycleLogMetadata(
                        conversationID: conversationID, provider: provider, byteCount: offset)
                    metadata["elapsed_ms"] = String(Int(Date().timeIntervalSince(startedAt) * 1000))
                    ToasttyLog.info("Remote transcript tailer caught up", category: .automation, metadata: metadata)
                    await onEvent(conversationID, .initialReadComplete)
                }

                try? await Task.sleep(nanoseconds: pollInterval)
            }
            var metadata = Self.lifecycleLogMetadata(
                conversationID: conversationID, provider: provider, byteCount: offset)
            metadata["caught_up"] = String(initialReadCompleted)
            ToasttyLog.info("Remote transcript tailer stopped", category: .automation, metadata: metadata)
        }
    }

    nonisolated private static func rememberFileEvents(
        _ observations: [ProviderTranscriptObservation], provider: AgentKind, in ids: inout Set<String>,
        cards: inout Set<String>
    ) {
        for observation in observations {
            switch observation.payload {
            case .transcript, .interactionPresented:
                let id = ConversationProjector.eventID(provider: provider, fingerprint: observation.fingerprint)
                ids.insert(id)
                if case .transcript(let payload) = observation.payload, RemoteConversationProjectionStore.isCardEvent(payload) {
                    cards.insert(id)
                }
            default: continue
            }
        }
    }

    nonisolated private static func observationsEvent(
        _ observations: [ProviderTranscriptObservation]
    ) -> Event {
        .observations(
            observations,
            linkedFileReferences: RemoteConversationProjectionStore.linkedFileReferences(
                in: observations))
    }

    func stop(reason: String = "owner") {
        guard let task else { return }
        var metadata = Self.lifecycleLogMetadata(conversationID: conversationID, provider: provider)
        metadata["reason"] = reason
        metadata["caught_up"] = String(isReadingInitialContent == false)
        ToasttyLog.info("Stopping remote transcript tailer", category: .automation, metadata: metadata)
        task.cancel()
        self.task = nil
    }

    /// Routine tailer logs describe only the parser category and safe size
    /// facts. Transcript paths and filesystem error descriptions can contain a
    /// login, hostname, workspace path, or session title, so neither crosses
    /// this logging boundary.
    nonisolated static func readFailureLogMetadata(provider: AgentKind) -> [String: String] {
        ["provider": provider.rawValue]
    }

    /// Lifecycle logs carry the conversation and safe size facts, never the
    /// transcript path (see `readFailureLogMetadata`).
    nonisolated static func lifecycleLogMetadata(
        conversationID: RemoteConversationID,
        provider: AgentKind,
        byteCount: UInt64? = nil
    ) -> [String: String] {
        var metadata = [
            "conversation_id": conversationID.rawValue.uuidString,
            "provider": provider.rawValue,
        ]
        if let byteCount { metadata["bytes"] = String(byteCount) }
        return metadata
    }

    nonisolated static func oversizedRecordLogMetadata(provider: AgentKind, byteCount: Int) -> [String: String] {
        [
            "provider": provider.rawValue,
            "bytes": "\(max(0, byteCount))",
        ]
    }

    private struct FileIdentity: Equatable, Sendable {
        let deviceNumber: UInt64
        let fileNumber: UInt64

        init(attributes: [FileAttributeKey: Any]) {
            deviceNumber = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
            fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
    }
}
