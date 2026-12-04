import CoreState
import Foundation
import Glibc

extension CoordinatorDictation {
    enum PushToTalkStart {
        case unavailable
        case needsKey
        case started(release: @MainActor () -> Void)
    }

    convenience init() {
        let directory = ToasttyRuntimePaths.resolve().configDirectoryURL
        self.init(
            keys: LinuxDictationKeyStore(file: directory.appending(path: "coordinator-dictation-key")),
            requestPermission: { true },
            startRecording: { try LinuxDictationRecording(testAudio: LinuxDictationRecording.testAudioFile) },
            transcribe: { try await OpenAIDictationClient.transcribe($0, key: $1, format: .wav) },
            startLive: { try OpenAILiveDictation(key: $0, onUpdate: $1) }
        )
    }

    /// A release belongs to the recording started by this press, not to a
    /// later recording started by the microphone button or another composer.
    func beginPushToTalk(onTranscript: @escaping @MainActor (String) -> Void) -> PushToTalkStart {
        guard !isBusy else { return .unavailable }
        if toggle(onTranscript: onTranscript) == .needsKey { return .needsKey }
        guard phase == .requestingPermission else { return .unavailable }

        var ownsRecording = true
        let observation = $phase.sink { phase in
            if phase == .idle || phase == .transcribing { ownsRecording = false }
        }
        return .started { [weak self] in
            observation.cancel()
            guard ownsRecording, let self else { return }
            ownsRecording = false
            switch self.phase {
            case .requestingPermission: self.cancel()
            case .recording: self.toggle(onTranscript: onTranscript)
            case .idle, .transcribing: break
            }
        }
    }
}

/// GStreamer uses the default microphone selected by the Linux desktop and
/// writes raw PCM to a pipe. Anonymously piping audio means capture doesn't
/// leave a file behind, and the pipe breaks if Toastty exits unexpectedly.
/// It records at the live transcription's 24 kHz, which the clip upload
/// accepts too.
@MainActor
final class LinuxDictationRecording: CoordinatorAudioRecording {
    nonisolated static let sampleRate = UInt32(OpenAILiveDictation.sampleRate)
    private static let gstreamer = "/usr/bin/gst-launch-1.0"
    private let process = Process()
    private let pipe = Pipe()
    private let pcm = LinuxDictationPCM()

    /// A WAV file that a runtime-isolated run plays in place of the
    /// microphone, so automated checks can dictate real speech in real time.
    static var testAudioFile: URL? {
        guard ToasttyRuntimePaths.resolve().runtimeHomeURL != nil,
              let path = ProcessInfo.processInfo.environment["TOASTTY_DICTATION_TEST_AUDIO"], !path.isEmpty
        else { return nil }
        return URL(filePath: path)
    }

    init(testTone: Bool = false, testAudio: URL? = nil) throws {
        let executable = Self.gstreamer
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw CoordinatorDictationError.captureUnavailable
        }
        process.executableURL = URL(filePath: executable)
        let source = if let testAudio {
            ["filesrc", "location=\(testAudio.path)", "!", "wavparse"]
        } else if testTone {
            ["audiotestsrc", "is-live=true"]
        } else {
            ["autoaudiosrc"]
        }
        process.arguments = ["-q"] + source + [
            "!", "audioconvert", "!", "audioresample", "!",
            "audio/x-raw,format=S16LE,layout=interleaved,rate=\(Self.sampleRate),channels=1", "!",
            // A file plays at the speed of speech; the microphone already does.
            "fdsink", "fd=1", "sync=\(testAudio != nil)",
        ]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [pcm] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            else { pcm.append(data) }
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            throw CoordinatorDictationError.captureFailed
        }
    }

    deinit {
        pipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }

    func finish() throws -> Data {
        let exitedEarly = !process.isRunning
        stop()
        let audio = pcm.take()
        guard !audio.isEmpty else {
            throw exitedEarly ? CoordinatorDictationError.captureFailed : .noAudio
        }
        return Self.wave(audio)
    }

    func discard() {
        stop()
        _ = pcm.take()
    }

    private func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }

    var capturedBytes: Int { pcm.count }

    func streamAudio(to sink: @escaping @Sendable (Data) -> Void) {
        pcm.stream(to: sink)
    }

    /// One quiet, 80 ms tone on the default output. Starting the recorder
    /// doesn't depend on playback being available.
    static func playStartCue() {
        let player = Process()
        player.executableURL = URL(filePath: gstreamer)
        player.arguments = [
            "-q", "audiotestsrc", "freq=750", "volume=0.12", "samplesperbuffer=3840", "num-buffers=1",
            "!", "audio/x-raw,rate=48000", "!", "audioconvert", "!", "audioresample", "!", "autoaudiosink",
        ]
        player.standardInput = FileHandle.nullDevice
        player.standardOutput = FileHandle.nullDevice
        player.standardError = FileHandle.nullDevice
        try? player.run()
    }

    /// A mono 16-bit PCM WAV is accepted by OpenAI without a codec step.
    private static func wave(_ pcm: Data) -> Data {
        let size = UInt32(pcm.count & ~1)
        var wav = Data("RIFF".utf8)
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { wav.append(contentsOf: $0) }
        }
        number(size + 36)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        number(UInt32(16))
        number(UInt16(1))
        number(UInt16(1))
        number(sampleRate)
        number(sampleRate * 2)
        number(UInt16(2))
        number(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        number(size)
        wav.append(pcm.prefix(Int(size)))
        return wav
    }
}

private final class LinuxDictationPCM: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var taken = false
    private var sink: (@Sendable (Data) -> Void)?
    private let maxBytes = Int(CoordinatorDictation.maximumDuration) * Int(LinuxDictationRecording.sampleRate) * 2

    var count: Int { lock.withLock { data.count } }

    /// The sink gets chunks in order: it is called under the lock.
    func append(_ chunk: Data) {
        lock.withLock {
            guard !taken else { return }
            let kept = chunk.prefix(maxBytes - data.count)
            data.append(kept)
            if !kept.isEmpty { sink?(kept) }
        }
    }

    func stream(to sink: @escaping @Sendable (Data) -> Void) {
        lock.withLock {
            guard !taken else { return }
            if !data.isEmpty { sink(data) }
            self.sink = sink
        }
    }

    func take() -> Data {
        lock.withLock {
            let result = data
            taken = true
            sink = nil
            data = Data()
            return result
        }
    }
}

/// Matches Linux webhook storage: separate from normal settings and scoped
/// to the current runtime. Never writes a key into a world-readable file.
struct LinuxDictationKeyStore: DictationKeyStoring {
    let file: URL

    func read() throws -> String? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 && errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw CoordinatorDictationError.keyStoreUnavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_uid == getuid(),
              attributes.st_mode & S_IFMT == S_IFREG, attributes.st_mode & 0o077 == 0,
              let data = try handle.read(upToCount: 1025), data.count <= 1024,
              let key = String(data: data, encoding: .utf8) else {
            throw CoordinatorDictationError.keyStoreUnavailable
        }
        return key
    }

    func save(_ key: String) throws {
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let scratch = parent.appending(path: ".coordinator-dictation-\(UUID()).tmp")
        let descriptor = open(scratch.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CoordinatorDictationError.keyStoreUnavailable }
        defer { _ = unlink(scratch.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data(key.utf8))
        try handle.close()
        guard rename(scratch.path, file.path) == 0 else { throw CoordinatorDictationError.keyStoreUnavailable }
    }

    func remove() throws {
        guard unlink(file.path) == 0 || errno == ENOENT else { throw CoordinatorDictationError.keyStoreUnavailable }
    }
}
