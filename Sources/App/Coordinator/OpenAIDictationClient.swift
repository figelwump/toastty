import Foundation

enum CoordinatorDictationError: Error, LocalizedError, Equatable {
    case keyInvalid
    case keyStoreUnavailable
    case keyRejected
    case microphoneDenied
    case captureFailed
    case captureUnavailable
    case noAudio
    case clipTooLarge
    case noSpeech
    case rateLimited
    case unreachable
    case serviceUnavailable

    var errorDescription: String? {
        switch self {
        case .keyInvalid: "Enter a valid OpenAI API key."
        case .keyStoreUnavailable: "Toastty couldn’t access the saved OpenAI API key."
        case .keyRejected: "OpenAI rejected the API key or its permissions. Check the key and try again."
        case .microphoneDenied: "Allow Toastty to use the microphone in System Settings → Privacy & Security → Microphone."
        case .captureFailed: "Toastty couldn’t record audio. Check your microphone and try again."
        case .captureUnavailable: "Linux dictation needs GStreamer audio tools. Install gstreamer1.0-tools and gstreamer1.0-plugins-good."
        case .noAudio: "No audio was recorded. Try again."
        case .clipTooLarge: "The recording is too large. Try a shorter clip."
        case .noSpeech: "No speech was transcribed. Try again."
        case .rateLimited: "OpenAI couldn’t transcribe this clip. Check your API credits or rate limits, then try again."
        case .unreachable: "Couldn’t reach OpenAI. Check your connection and try again."
        case .serviceUnavailable: "OpenAI couldn’t transcribe this clip. Try again."
        }
    }
}

/// Sends only the audio clip and the model name, never the coordinator draft.
enum OpenAIDictationClient {
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    static let maximumClipBytes = 5 * 1024 * 1024
    private static let maximumResponseBytes = 64 * 1024

    enum Format {
        case m4a, wav

        var extensionName: String { self == .m4a ? "m4a" : "wav" }
        var mimeType: String { self == .m4a ? "audio/mp4" : "audio/wav" }
    }

    static func transcribe(
        _ clip: Data, key: String, format: Format = .m4a, protocolClasses: [AnyClass]? = nil
    ) async throws -> String {
        let request = try request(for: clip, key: key, format: format)
        let receiver = ReplyReceiver()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        if let protocolClasses { config.protocolClasses = protocolClasses }
        let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        let data = try await withTaskCancellationHandler {
            try await receiver.receive(task)
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        return try transcript(from: data)
    }

    static func cleanedKey(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 1024, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return nil
        }
        return key
    }

    static func request(for clip: Data, key: String, format: Format = .m4a) throws -> URLRequest {
        guard !clip.isEmpty else { throw CoordinatorDictationError.noAudio }
        guard clip.count <= maximumClipBytes else { throw CoordinatorDictationError.clipTooLarge }
        guard let key = cleanedKey(key) else { throw CoordinatorDictationError.keyInvalid }

        let boundary = UUID().uuidString
        var body = Data((
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\ngpt-transcribe\r\n"
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.\(format.extensionName)\"\r\n"
            + "Content-Type: \(format.mimeType)\r\n\r\n"
        ).utf8)
        body.append(clip)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    static func checkStatus(_ status: Int) throws {
        switch status {
        case 200...299: return
        case 401, 403: throw CoordinatorDictationError.keyRejected
        case 413: throw CoordinatorDictationError.clipTooLarge
        case 429: throw CoordinatorDictationError.rateLimited
        default: throw CoordinatorDictationError.serviceUnavailable
        }
    }

    static func transcript(from data: Data) throws -> String {
        struct Response: Decodable { let text: String }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw CoordinatorDictationError.serviceUnavailable
        }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CoordinatorDictationError.noSpeech }
        return text
    }

    /// One request per delegate. URLSession serializes the response callbacks;
    /// the lock protects the handoff to/from the async caller.
    private final class ReplyReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<Data, any Error>?
        private var completed: Result<Data, any Error>?
        private var data = Data()
        private var failure: CoordinatorDictationError?

        func receive(_ task: URLSessionDataTask) async throws -> Data {
            try await withCheckedThrowingContinuation { waiter in
                let result: Result<Data, any Error>? = lock.withLock {
                    if let completed { return completed }
                    self.waiter = waiter
                    return nil
                }
                if let result {
                    waiter.resume(with: result)
                } else {
                    task.resume()
                }
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            do {
                guard let http = response as? HTTPURLResponse, http.url == OpenAIDictationClient.endpoint else {
                    throw CoordinatorDictationError.serviceUnavailable
                }
                try OpenAIDictationClient.checkStatus(http.statusCode)
                completionHandler(.allow)
            } catch {
                failure = error as? CoordinatorDictationError ?? .serviceUnavailable
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard failure == nil else { return }
            guard chunk.count <= OpenAIDictationClient.maximumResponseBytes - data.count else {
                failure = .serviceUnavailable
                dataTask.cancel()
                return
            }
            data.append(chunk)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let result: Result<Data, any Error>
            if let failure {
                result = .failure(failure)
            } else if error != nil {
                result = .failure(CoordinatorDictationError.unreachable)
            } else {
                result = .success(data)
            }
            let waiter = lock.withLock {
                completed = result
                let waiter = self.waiter
                self.waiter = nil
                return waiter
            }
            waiter?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

@MainActor
protocol DictationKeyStoring {
    func read() throws -> String?
    func save(_ key: String) throws
    func remove() throws
}
