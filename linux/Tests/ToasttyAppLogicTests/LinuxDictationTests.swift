import Foundation
import FoundationNetworking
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
        // 24 kHz, the live transcription's rate.
        #expect(wav[24..<28].elementsEqual([0xc0, 0x5d, 0, 0]))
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

    @Test func pushToTalkUploadsOnceOnReleaseAndReturnsDraftText() async throws {
        let capture = CaptureStub()
        let dictation = CoordinatorDictation(
            keys: KeyStub("test-key"),
            requestPermission: { true },
            startRecording: { capture },
            transcribe: { clip, _ in
                #expect(clip == CaptureStub.clip)
                return "Add to draft."
            }
        )
        var transcript: String?
        let release = try releaseAction(dictation.beginPushToTalk { transcript = $0 })
        try await waitFor { dictation.phase == .recording }
        #expect(capture.finishes == 0)
        #expect(transcript == nil)
        release()
        #expect(dictation.phase == .transcribing)
        release()
        try await waitFor { dictation.phase == .idle }
        #expect(capture.finishes == 1)
        #expect(transcript == "Add to draft.")
    }

    @Test func holdingShowsLiveWordsAndReleaseUsesTheLiveTranscript() async throws {
        let live = ImmediateLiveStub(final: "Live words.")
        let dictation = CoordinatorDictation(
            keys: KeyStub("test-key"),
            requestPermission: { true },
            startRecording: { CaptureStub() },
            transcribe: { _, _ in
                Issue.record("Uploaded the clip although the live transcript finished")
                return ""
            },
            startLive: { _, onUpdate in live.start(onUpdate) }
        )
        var transcript: String?
        let release = try releaseAction(dictation.beginPushToTalk { transcript = $0 })
        try await waitFor { dictation.phase == .recording }
        live.say("Live")
        try await waitFor { dictation.liveTranscript == "Live" }
        release()
        try await waitFor { dictation.phase == .idle }
        #expect(transcript == "Live words.")
        #expect(dictation.liveTranscript.isEmpty)
    }

    @Test func earlyReleasePreventsCaptureStarting() async throws {
        var grantPermission: CheckedContinuation<Bool, Never>?
        let dictation = CoordinatorDictation(
            keys: KeyStub("test-key"),
            requestPermission: { await withCheckedContinuation { grantPermission = $0 } },
            startRecording: {
                Issue.record("Permission resolved after release, but capture still started")
                return CaptureStub()
            },
            transcribe: { _, _ in throw CoordinatorDictationError.serviceUnavailable }
        )
        let release = try releaseAction(dictation.beginPushToTalk { _ in Issue.record("Uploaded after early release") })
        try await waitFor { grantPermission != nil }
        release()
        #expect(dictation.phase == .idle)
        grantPermission?.resume(returning: true)
        await Task.yield()
        #expect(dictation.phase == .idle)
    }

    @Test func cancelledHoldCannotStopALaterClickRecording() async throws {
        let capture = CaptureStub()
        let dictation = CoordinatorDictation(
            keys: KeyStub("test-key"), requestPermission: { true }, startRecording: { capture },
            transcribe: { _, _ in throw CoordinatorDictationError.serviceUnavailable }
        )
        let release = try releaseAction(dictation.beginPushToTalk { _ in Issue.record("Cancelled hold uploaded") })
        try await waitFor { dictation.phase == .recording }
        dictation.cancel()
        dictation.toggle { _ in Issue.record("Old key release stopped a click recording") }
        try await waitFor { dictation.phase == .recording }
        if case .unavailable = dictation.beginPushToTalk(onTranscript: { _ in }) {
            release()
            #expect(dictation.phase == .recording)
            #expect(capture.finishes == 0)
        } else {
            Issue.record("A hold took ownership of a click recording")
        }
        dictation.cancel()
    }

    @Test func pushToTalkWithoutKeyRequestsSetupWithoutRecording() {
        let dictation = CoordinatorDictation(
            keys: KeyStub(nil),
            requestPermission: { Issue.record("Asked for the microphone before key setup"); return true },
            startRecording: { Issue.record("Started recording before key setup"); return CaptureStub() },
            transcribe: { _, _ in throw CoordinatorDictationError.serviceUnavailable }
        )
        guard case .needsKey = dictation.beginPushToTalk(onTranscript: { _ in }) else {
            Issue.record("Missing key should request setup")
            return
        }
        #expect(dictation.phase == .idle)
    }

    private func releaseAction(_ start: CoordinatorDictation.PushToTalkStart) throws -> @MainActor () -> Void {
        guard case let .started(release) = start else { throw TestError.notStarted }
        return release
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    private enum TestError: Error { case notStarted }

    private struct KeyStub: DictationKeyStoring {
        let key: String?
        init(_ key: String?) { self.key = key }
        func read() throws -> String? { key }
        func save(_ key: String) throws {}
        func remove() throws {}
    }

    private final class CaptureStub: CoordinatorAudioRecording {
        nonisolated static let clip = Data([1, 2, 3])
        private(set) var finishes = 0
        func finish() throws -> Data {
            finishes += 1
            return Self.clip
        }
        func discard() {}
    }

    /// One session serves every request: Linux Foundation crashed when a
    /// per-request session was freed while libcurl still held its connection.
    @Test func oneSessionServesRepeatedRequestsAndKeepsEachReplySeparate() async throws {
        let session = OpenAIDictationClient.makeSession(protocolClasses: [LinuxDictationReplyStub.self])
        let clip = Data([1, 2, 3])
        for _ in 0..<3 {
            #expect(try await OpenAIDictationClient.transcribe(clip, key: "test-key", format: .wav, session: session) == "A draft.")
            await #expect(throws: CoordinatorDictationError.rateLimited) {
                try await OpenAIDictationClient.transcribe(clip, key: "stub-rate-limited", format: .wav, session: session)
            }
            await #expect(throws: CoordinatorDictationError.serviceUnavailable) {
                try await OpenAIDictationClient.transcribe(clip, key: "stub-oversized", format: .wav, session: session)
            }
        }
        async let first = OpenAIDictationClient.transcribe(clip, key: "test-key", format: .wav, session: session)
        async let second = OpenAIDictationClient.transcribe(clip, key: "test-key", format: .wav, session: session)
        #expect(try await [first, second] == ["A draft.", "A draft."])
        #expect(OpenAIDictationClient.session === OpenAIDictationClient.session)
    }
}

private final class LinuxDictationReplyStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "Authorization")
        let status = key == "Bearer stub-rate-limited" ? 429 : 200
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if key == "Bearer stub-oversized" {
            client?.urlProtocol(self, didLoad: Data(count: 65 * 1024))
        } else {
            client?.urlProtocol(self, didLoad: Data(#"{"text":"A draft."}"#.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class ImmediateLiveStub: CoordinatorLiveTranscription, @unchecked Sendable {
    private let final: String
    private let lock = NSLock()
    private var onUpdate: (@Sendable (CoordinatorLiveUpdate) -> Void)?

    init(final: String) { self.final = final }

    func start(_ onUpdate: @escaping @Sendable (CoordinatorLiveUpdate) -> Void) -> ImmediateLiveStub {
        lock.withLock { self.onUpdate = onUpdate }
        return self
    }

    func say(_ text: String) { lock.withLock { onUpdate }?(.text(text)) }
    func append(_ pcm: Data) {}
    func finish() async throws -> String { final }
    func cancel() {}
}
