import AppKit
import AVFoundation
import CoreState
import Foundation
import Security

extension CoordinatorDictation {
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
            throw CoordinatorDictationError.keyStoreUnavailable
        }
        return key
    }

    func save(_ key: String) throws {
        let data = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw CoordinatorDictationError.keyStoreUnavailable }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "Toastty coordinator dictation"
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw CoordinatorDictationError.keyStoreUnavailable
        }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CoordinatorDictationError.keyStoreUnavailable
        }
    }
}
