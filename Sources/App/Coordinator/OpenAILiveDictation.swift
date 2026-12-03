import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a live transcription reports while the user speaks.
enum CoordinatorLiveUpdate: Equatable, Sendable {
    /// Everything heard so far.
    case text(String)
    /// The live text stopped. Stopping still transcribes the whole clip.
    case failed
}

/// A transcription that receives the microphone's audio while it records.
protocol CoordinatorLiveTranscription: AnyObject, Sendable {
    /// 24 kHz mono 16-bit little-endian PCM. Callable from any thread.
    func append(_ pcm: Data)
    /// Ends the audio and returns the final transcript.
    func finish() async throws -> String
    func cancel()
}

/// Streams the microphone to OpenAI's realtime transcription socket, which
/// returns words while the user speaks. Sends only audio and the model name,
/// never the coordinator draft.
final class OpenAILiveDictation: CoordinatorLiveTranscription, @unchecked Sendable {
    static let endpoint = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!
    static let model = "gpt-live-transcribe"
    static let sampleRate = 24_000
    /// 100 ms of audio per message.
    static let chunkBytes = sampleRate / 10 * 2
    private static let maximumMessageBytes = 256 * 1024

    /// One session for the life of the process, as `OpenAIDictationClient`
    /// keeps one: Linux Foundation crashes when it frees a session whose
    /// libcurl handle still holds a connection. Its own, because a socket
    /// stays open for the whole recording, longer than an upload may take.
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = CoordinatorDictation.maximumDuration + 120
        return URLSession(configuration: config)
    }()

    enum Event: Equatable {
        case delta(String)
        case completed(String)
        case failed
    }

    private let lock = NSLock()
    private let socket: URLSessionWebSocketTask
    private let onUpdate: @Sendable (CoordinatorLiveUpdate) -> Void
    private let outgoing: AsyncStream<String>.Continuation
    private let finalTimeout: Duration
    private var pending = Data()
    private var sentAudio = false
    private var heard = ""
    private var outcome: Result<String, CoordinatorDictationError>?
    private var waiter: CheckedContinuation<String, any Error>?

    init(
        key: String,
        session: URLSession = OpenAILiveDictation.session,
        finalTimeout: Duration = .seconds(10),
        onUpdate: @escaping @Sendable (CoordinatorLiveUpdate) -> Void
    ) throws {
        guard let key = OpenAIDictationClient.cleanedKey(key) else { throw CoordinatorDictationError.keyInvalid }
        var request = URLRequest(url: Self.endpoint)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = Self.maximumMessageBytes
        self.onUpdate = onUpdate
        self.finalTimeout = finalTimeout
        let (messages, outgoing) = AsyncStream<String>.makeStream()
        self.outgoing = outgoing
        outgoing.yield(Self.sessionUpdate)
        socket.resume()
        Task { [weak self, socket] in
            do {
                for await message in messages { try await socket.send(.string(message)) }
            } catch {
                self?.end(.failure(.unreachable))
            }
        }
        Task { [weak self, socket] in
            while true {
                do {
                    guard case let .string(text) = try await socket.receive() else { continue }
                    guard let self else { return }
                    if self.handle(text) == false { return }
                } catch {
                    self?.end(.failure(.unreachable))
                    return
                }
            }
        }
    }

    deinit { socket.cancel(with: .goingAway, reason: nil) }

    func append(_ pcm: Data) {
        lock.withLock {
            guard outcome == nil else { return }
            pending.append(pcm)
            while pending.count >= Self.chunkBytes {
                outgoing.yield(Self.appendMessage(pending.prefix(Self.chunkBytes)))
                pending.removeFirst(Self.chunkBytes)
                sentAudio = true
            }
        }
    }

    func finish() async throws -> String {
        let hasAudio = lock.withLock {
            let tail = pending.prefix(pending.count & ~1)
            pending = Data()
            if !tail.isEmpty, outcome == nil {
                outgoing.yield(Self.appendMessage(tail))
                sentAudio = true
            }
            return sentAudio
        }
        guard hasAudio else {
            end(.failure(.noAudio))
            throw CoordinatorDictationError.noAudio
        }
        outgoing.yield(#"{"type":"input_audio_buffer.commit"}"#)
        outgoing.finish()
        let timeout = Task { [weak self, finalTimeout] in
            guard (try? await Task.sleep(for: finalTimeout)) != nil else { return }
            self?.end(.failure(.serviceUnavailable))
        }
        defer {
            timeout.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                let result: Result<String, CoordinatorDictationError>? = lock.withLock {
                    if let outcome { return outcome }
                    self.waiter = waiter
                    return nil
                }
                if let result { waiter.resume(with: result) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        end(.failure(.serviceUnavailable), notify: false)
    }

    /// Returns false once the session has ended.
    private func handle(_ text: String) -> Bool {
        switch Self.event(from: text) {
        case let .delta(delta):
            let heard: String? = lock.withLock {
                guard outcome == nil else { return nil }
                self.heard += delta
                return self.heard
            }
            guard let heard else { return false }
            onUpdate(.text(heard))
        case let .completed(transcript):
            let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            end(text.isEmpty ? .failure(.noSpeech) : .success(text), notify: false)
            return false
        case .failed:
            end(.failure(.serviceUnavailable))
            return false
        case nil:
            break
        }
        return true
    }

    private func end(_ result: Result<String, CoordinatorDictationError>, notify: Bool = true) {
        let waiter: CheckedContinuation<String, any Error>?? = lock.withLock {
            guard outcome == nil else { return nil }
            outcome = result
            pending = Data()
            let waiter = self.waiter
            self.waiter = nil
            return .some(waiter)
        }
        guard let waiter else { return }
        outgoing.finish()
        if case .failure = result {
            socket.cancel(with: .goingAway, reason: nil)
            if notify { onUpdate(.failed) }
        }
        waiter?.resume(with: result)
    }

    static func event(from text: String) -> Event? {
        struct Message: Decodable {
            let type: String
            let delta: String?
            let transcript: String?
        }
        guard let message = try? JSONDecoder().decode(Message.self, from: Data(text.utf8)) else { return nil }
        switch message.type {
        case "conversation.item.input_audio_transcription.delta":
            return message.delta.map(Event.delta)
        case "conversation.item.input_audio_transcription.completed":
            return .completed(message.transcript ?? "")
        case "conversation.item.input_audio_transcription.failed", "error":
            return .failed
        default:
            return nil
        }
    }

    /// Turn detection is off: the session transcribes one turn, which ends
    /// when the user stops recording.
    static let sessionUpdate = #"{"type":"session.update","session":{"type":"transcription","audio":{"input":{"format":{"type":"audio/pcm","rate":24000},"transcription":{"model":"gpt-live-transcribe"},"turn_detection":null}}}}"#

    static func appendMessage(_ pcm: Data) -> String {
        #"{"type":"input_audio_buffer.append","audio":""# + pcm.base64EncodedString() + #""}"#
    }
}
