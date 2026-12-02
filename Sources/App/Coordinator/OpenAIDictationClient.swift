import Foundation
import Security

enum CoordinatorDictationError: Error, LocalizedError, Equatable {
    case keyInvalid
    case keychainUnavailable
    case keyRejected
    case microphoneDenied
    case captureFailed
    case noAudio
    case clipTooLarge
    case noSpeech
    case rateLimited
    case unreachable
    case serviceUnavailable

    var errorDescription: String? {
        switch self {
        case .keyInvalid: "Enter a valid OpenAI API key."
        case .keychainUnavailable: "Toastty couldn’t access the API key in the Mac Keychain."
        case .keyRejected: "OpenAI rejected the API key or its permissions. Check the key and try again."
        case .microphoneDenied: "Allow Toastty to use the microphone in System Settings → Privacy & Security → Microphone."
        case .captureFailed: "Toastty couldn’t record audio. Check your microphone and try again."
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

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func transcribe(_ clip: Data, key: String) async throws -> String {
        let request = try request(for: clip, key: key)
        let result: (URLSession.AsyncBytes, URLResponse)
        do {
            result = try await session.bytes(for: request)
        } catch {
            try Task.checkCancellation()
            throw CoordinatorDictationError.unreachable
        }
        let (bytes, response) = result
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == endpoint else {
            throw CoordinatorDictationError.serviceUnavailable
        }
        try checkStatus(http.statusCode)

        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < maximumResponseBytes else {
                    throw CoordinatorDictationError.serviceUnavailable
                }
                data.append(byte)
            }
        } catch let error as CoordinatorDictationError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw CoordinatorDictationError.unreachable
        }
        return try transcript(from: data)
    }

    static func cleanedKey(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 1024, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return nil
        }
        return key
    }

    static func request(for clip: Data, key: String) throws -> URLRequest {
        guard !clip.isEmpty else { throw CoordinatorDictationError.noAudio }
        guard clip.count <= maximumClipBytes else { throw CoordinatorDictationError.clipTooLarge }
        guard let key = cleanedKey(key) else { throw CoordinatorDictationError.keyInvalid }

        let boundary = UUID().uuidString
        var body = Data((
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\ngpt-transcribe\r\n"
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.m4a\"\r\n"
            + "Content-Type: audio/mp4\r\n\r\n"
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

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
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

/// A per-user Keychain item, separate from agent sign-ins and webhook credentials.
/// Runtime-isolated runs never access the production item.
struct DictationKeychain: DictationKeyStoring {
    let service: String

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "openai",
        ]
    }

    func read() throws -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw CoordinatorDictationError.keychainUnavailable
        }
        return key
    }

    func save(_ key: String) throws {
        let data = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw CoordinatorDictationError.keychainUnavailable }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "Toastty coordinator dictation"
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw CoordinatorDictationError.keychainUnavailable
        }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CoordinatorDictationError.keychainUnavailable
        }
    }
}
