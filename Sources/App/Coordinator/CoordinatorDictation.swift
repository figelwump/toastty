import AppKit
import AVFoundation
import Combine
import CoreState
import Foundation

/// The Mac coordinator's push-to-start, push-to-stop dictation. The owner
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

    static let maximumDuration: TimeInterval = 120

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var error: CoordinatorDictationError?
    var isBusy: Bool { phase != .idle }

    private let keys: any DictationKeyStoring
    private let requestPermission: @MainActor () async -> Bool
    private let canStartRecording: @MainActor () -> Bool
    private let startRecording: @MainActor () throws -> any CoordinatorAudioRecording
    private let transcribe: @Sendable (Data, String) async throws -> String
    private let recordingLimit: Duration
    private var recording: (any CoordinatorAudioRecording)?
    private var operation: Task<Void, Never>?

    convenience init() {
        let runtime = ToasttyRuntimePaths.resolve()
        let service = (Bundle.main.bundleIdentifier ?? "com.GiantThings.toastty") + ".coordinator-dictation"
        let isolatedService = runtime.runtimeHomeURL.map { service + "." + ToasttyRuntimeHashing.shortHash($0.path) }
        self.init(
            keys: DictationKeychain(service: isolatedService ?? service),
            requestPermission: {
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: return true
                case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
                case .denied, .restricted: return false
                @unknown default: return false
                }
            },
            canStartRecording: { NSApplication.shared.isActive },
            startRecording: { try MicrophoneDictationRecording(maximumDuration: CoordinatorDictation.maximumDuration) },
            transcribe: { try await OpenAIDictationClient.transcribe($0, key: $1) }
        )
    }

    init(
        keys: any DictationKeyStoring,
        requestPermission: @escaping @MainActor () async -> Bool,
        canStartRecording: @escaping @MainActor () -> Bool = { true },
        startRecording: @escaping @MainActor () throws -> any CoordinatorAudioRecording,
        recordingLimit: Duration = .seconds(CoordinatorDictation.maximumDuration),
        transcribe: @escaping @Sendable (Data, String) async throws -> String
    ) {
        self.keys = keys
        self.requestPermission = requestPermission
        self.canStartRecording = canStartRecording
        self.startRecording = startRecording
        self.recordingLimit = recordingLimit
        self.transcribe = transcribe
    }

    deinit { operation?.cancel() }

    /// A missing key opens setup without asking for microphone access.
    @discardableResult
    func toggle(onTranscript: @escaping @MainActor (String) -> Void) -> ToggleResult {
        switch phase {
        case .idle:
            error = nil
            do {
                guard let key = try keys.read(), OpenAIDictationClient.cleanedKey(key) != nil else { return .needsKey }
                begin(onTranscript: onTranscript)
            } catch {
                fail(.keychainUnavailable)
            }
        case .recording:
            finish(onTranscript: onTranscript)
        case .requestingPermission, .transcribing:
            break
        }
        return .handled
    }

    private func begin(onTranscript: @escaping @MainActor (String) -> Void) {
        phase = .requestingPermission
        operation = Task { [weak self, requestPermission] in
            let granted = await requestPermission()
            guard !Task.isCancelled, let self else { return }
            guard granted else { return self.fail(.microphoneDenied) }
            // Permission can arrive after the user switches to another app.
            guard self.canStartRecording() else { return self.cancel() }
            do {
                self.recording = try self.startRecording()
                self.phase = .recording
                self.armRecordingLimit(onTranscript: onTranscript)
            } catch {
                self.fail(.captureFailed)
            }
        }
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
            phase = .transcribing
            operation = Task { [weak self, transcribe] in
                do {
                    let transcript = try await transcribe(clip, key)
                    guard !Task.isCancelled, let self else { return }
                    self.operation = nil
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
}

@MainActor
private final class MicrophoneDictationRecording: CoordinatorAudioRecording {
    private let directory: URL
    private let file: URL
    private let recorder: AVAudioRecorder

    init(maximumDuration: TimeInterval) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "toastty-dictation-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let file = directory.appending(path: "dictation.m4a")
        do {
            let recorder = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 24_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ])
            guard recorder.record(forDuration: maximumDuration) else {
                throw CoordinatorDictationError.captureFailed
            }
            self.directory = directory
            self.file = file
            self.recorder = recorder
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func finish() throws -> Data {
        recorder.stop()
        defer { try? FileManager.default.removeItem(at: directory) }
        let count = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard count <= OpenAIDictationClient.maximumClipBytes else { throw CoordinatorDictationError.clipTooLarge }
        guard count > 0, let audio = try? AVAudioFile(forReading: file), audio.length > 0 else {
            throw CoordinatorDictationError.noAudio
        }
        return try Data(contentsOf: file)
    }

    func discard() {
        recorder.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}
