import Foundation
import Glibc
import Testing
@testable import ToasttyAppLogic

@MainActor
struct LinuxDictationTests {
    @Test func gstreamerCapturesATestToneAndReturnsAnOpenAIWAV() async throws {
        let recording = try LinuxDictationRecording(testTone: true)
        defer { recording.discard() }
        let deadline = ContinuousClock.now + .seconds(3)
        while recording.capturedBytes < 1024 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let wav = try recording.finish()
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<16], as: UTF8.self) == "WAVEfmt ")
        #expect(String(decoding: wav[36..<40], as: UTF8.self) == "data")
        #expect(wav[24..<28].elementsEqual([0x80, 0x3e, 0, 0]))
        #expect(wav.count >= 1068)
        #expect(wav.dropFirst(44).contains { $0 != 0 })
        let request = try OpenAIDictationClient.request(for: wav, key: "test-key", format: .wav)
        let body = try #require(request.httpBody)
        #expect(body.range(of: Data("filename=\"dictation.wav\"".utf8)) != nil)
        #expect(body.range(of: Data("Content-Type: audio/wav".utf8)) != nil)
        #expect(body.range(of: wav) != nil)
    }

    @Test func keyStorageWritesPrivateFilesAndRejectsInsecureFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "dictation-key")
        let store = LinuxDictationKeyStore(file: file)
        #expect(try store.read() == nil)
        try store.save("test-key")
        #expect(try store.read() == "test-key")
        let mode = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o600)
        try store.save("replacement-key")
        #expect(try store.read() == "replacement-key")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(throws: CoordinatorDictationError.keyStoreUnavailable) { try store.read() }
        let target = dir.appending(path: "target")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(throws: CoordinatorDictationError.keyStoreUnavailable) { try store.read() }
        try store.remove()
        #expect(try store.read() == nil)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }
}
