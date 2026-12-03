import Combine
import CoreState
import Foundation

/// The coordinator's push-to-start, push-to-stop dictation. The owner
/// cancels it when its composer closes or moves to a different chat surface.
@MainActor
final class CoordinatorDictation: ObservableObject {
    enum Phase: Equatable {
        case idle
        case requestingPermission
        case recording
        case transcribing
    }

    enum ToggleResult: Equatable {
        case handled
        case needsKey
    }

    nonisolated static let maximumDuration: TimeInterval = 120

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var error: CoordinatorDictationError?
    /// The words heard so far while a live transcription runs. The final
    /// transcript replaces them when recording stops.
    @Published private(set) var liveTranscript = ""
    /// A live transcription receives the audio. False when the platform has
    /// none or it failed; stopping then transcribes the whole clip.
    @Published private(set) var isLive = false
    var isBusy: Bool { phase != .idle }

    private let keys: any DictationKeyStoring
    private let requestPermission: @MainActor () async -> Bool
    private let canStartRecording: @MainActor () -> Bool
    private let startRecording: @MainActor () throws -> any CoordinatorAudioRecording
    private let transcribe: @Sendable (Data, String) async throws -> String
    private let startLive: LiveStarter?
    private let recordingLimit: Duration
    private var recording: (any CoordinatorAudioRecording)?
    private var live: (any CoordinatorLiveTranscription)?
    /// Counts live sessions so a late update from an ended one is ignored.
    private var liveGeneration = 0
    private var operation: Task<Void, Never>?

    init(
        keys: any DictationKeyStoring,
        requestPermission: @escaping @MainActor () async -> Bool,
        canStartRecording: @escaping @MainActor () -> Bool = { true },
        startRecording: @escaping @MainActor () throws -> any CoordinatorAudioRecording,
        recordingLimit: Duration = .seconds(CoordinatorDictation.maximumDuration),
        transcribe: @escaping @Sendable (Data, String) async throws -> String,
        startLive: LiveStarter? = nil
    ) {
        self.keys = keys
        self.requestPermission = requestPermission
        self.canStartRecording = canStartRecording
        self.startRecording = startRecording
        self.recordingLimit = recordingLimit
        self.transcribe = transcribe
        self.startLive = startLive
    }

    typealias LiveStarter = @MainActor (
        _ key: String, _ onUpdate: @escaping @Sendable (CoordinatorLiveUpdate) -> Void
    ) throws -> any CoordinatorLiveTranscription

    deinit { operation?.cancel() }

    /// A missing key opens setup without asking for microphone access.
    @discardableResult
    func toggle(onTranscript: @escaping @MainActor (String) -> Void) -> ToggleResult {
        switch phase {
        case .idle:
            error = nil
            do {
                guard let key = try keys.read(), OpenAIDictationClient.cleanedKey(key) != nil else { return .needsKey }
                begin(key: key, onTranscript: onTranscript)
            } catch {
                fail(.keyStoreUnavailable)
            }
        case .recording:
            finish(onTranscript: onTranscript)
        case .requestingPermission, .transcribing:
            break
        }
        return .handled
    }

    private func begin(key: String, onTranscript: @escaping @MainActor (String) -> Void) {
        phase = .requestingPermission
        operation = Task { [weak self, requestPermission] in
            let granted = await requestPermission()
            guard !Task.isCancelled, let self else { return }
            guard granted else { return self.fail(.microphoneDenied) }
            // Permission can arrive after the user switches to another app.
            guard self.canStartRecording() else { return self.cancel() }
            do {
                let recording = try self.startRecording()
                self.recording = recording
                self.phase = .recording
                self.startLiveTranscription(key: key, recording: recording)
                self.armRecordingLimit(onTranscript: onTranscript)
            } catch {
                self.fail(error as? CoordinatorDictationError ?? .captureFailed)
            }
        }
    }

    /// Live text is extra: if it can't start, the clip is transcribed when
    /// recording stops, as without it.
    private func startLiveTranscription(key: String, recording: any CoordinatorAudioRecording) {
        guard let startLive else { return }
        liveGeneration += 1
        let generation = liveGeneration
        do {
            let live = try startLive(key) { [weak self] update in
                Task { @MainActor in self?.showLive(update, generation: generation) }
            }
            self.live = live
            isLive = true
            recording.streamAudio { live.append($0) }
        } catch {
            live = nil
        }
    }

    private func showLive(_ update: CoordinatorLiveUpdate, generation: Int) {
        guard generation == liveGeneration, phase == .recording || phase == .transcribing else { return }
        switch update {
        case let .text(text):
            // Updates hop to the main actor one by one; keep the longest.
            if text.count >= liveTranscript.count { liveTranscript = text }
        case .failed:
            ToasttyLog.warning("Live dictation stopped while recording; the clip is transcribed when recording stops", category: .tasks)
            isLive = false
        }
    }

    private func endLive() {
        liveGeneration += 1
        live?.cancel()
        live = nil
        if isLive { isLive = false }
        if !liveTranscript.isEmpty { liveTranscript = "" }
    }

    private func armRecordingLimit(onTranscript: @escaping @MainActor (String) -> Void) {
        operation = Task { [weak self, recordingLimit] in
            do {
                try await Task.sleep(for: recordingLimit)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.finish(onTranscript: onTranscript)
        }
    }

    private func finish(onTranscript: @escaping @MainActor (String) -> Void) {
        guard let recording else { return }
        operation?.cancel()
        self.recording = nil
        do {
            // Stop first so Keychain or network work never keeps the mic open.
            let clip = try recording.finish()
            guard let key = try keys.read() else { return fail(.keyRejected) }
            let live = isLive ? self.live : nil
            phase = .transcribing
            operation = Task { [weak self, transcribe] in
                do {
                    var transcript: String?
                    if let live {
                        do {
                            transcript = try await live.finish()
                        } catch {
                            try Task.checkCancellation()
                            ToasttyLog.warning("Live dictation gave no final text; transcribing the whole clip", category: .tasks, metadata: [
                                "reason": "\(error as? CoordinatorDictationError ?? .serviceUnavailable)",
                            ])
                        }
                    }
                    try Task.checkCancellation()
                    // Without a live result, the whole clip still has every word.
                    if transcript == nil { transcript = try await transcribe(clip, key) }
                    guard !Task.isCancelled, let self, let transcript else { return }
                    self.operation = nil
                    self.endLive()
                    self.phase = .idle
                    onTranscript(transcript)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.fail(error as? CoordinatorDictationError ?? .serviceUnavailable)
                }
            }
        } catch {
            fail(error as? CoordinatorDictationError ?? .captureFailed)
        }
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        recording?.discard()
        recording = nil
        endLive()
        if phase != .idle { phase = .idle }
    }

    private func fail(_ error: CoordinatorDictationError) {
        cancel()
        self.error = error
    }

    func hasSavedKey() throws -> Bool { try keys.read() != nil }

    func saveKey(_ input: String) throws {
        guard let key = OpenAIDictationClient.cleanedKey(input) else { throw CoordinatorDictationError.keyInvalid }
        try keys.save(key)
        error = nil
    }

    func removeKey() throws {
        try keys.remove()
        error = nil
    }

    static func appending(_ transcript: String, to draft: String) -> String {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return draft }
        guard let last = draft.last else { return text }
        return draft + (last.isWhitespace ? "" : " ") + text
    }
}

@MainActor
protocol CoordinatorAudioRecording: AnyObject {
    func finish() throws -> Data
    func discard()
    /// Sends the audio recorded so far, then each new chunk, as 24 kHz mono
    /// 16-bit PCM from any thread. A recorder that can't stream ignores it.
    func streamAudio(to sink: @escaping @Sendable (Data) -> Void)
}

extension CoordinatorAudioRecording {
    func streamAudio(to sink: @escaping @Sendable (Data) -> Void) {}
}
