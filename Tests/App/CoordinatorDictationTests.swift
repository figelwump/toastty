import Foundation
import Testing
@testable import ToasttyApp

@MainActor
struct CoordinatorDictationTests {
    @Test func missingKeyOpensSetupWithoutStartingTheMicrophone() throws {
        let keys = KeyStub()
        let dictation = makeDictation(keys: keys, permission: {
            Issue.record("Opening key setup must not ask for microphone permission.")
            return false
        }, record: {
            Issue.record("Opening key setup must not start a recording.")
            return CaptureStub()
        })
        #expect(dictation.toggle { _ in Issue.record("No clip was recorded.") } == .needsKey)
        #expect(dictation.phase == .idle)
        #expect(throws: CoordinatorDictationError.keyInvalid) { try dictation.saveKey(" \n") }
        try dictation.saveKey(" test-project-key \n")
        #expect(try dictation.hasSavedKey())
        #expect(keys.key == "test-project-key")
        try dictation.removeKey()
        #expect(try !dictation.hasSavedKey())
    }

    @Test func deniedPermissionNeverStartsRecording() async throws {
        let dictation = makeDictation(permission: { false }, record: {
            Issue.record("Recording began after microphone access was denied.")
            return CaptureStub()
        })
        dictation.toggle { _ in Issue.record("No clip was recorded.") }
        try await waitFor { dictation.error == .microphoneDenied }
        #expect(dictation.phase == .idle)
    }

    @Test func permissionGrantedAfterLeavingToasttyNeverStartsRecording() async throws {
        let dictation = CoordinatorDictation(
            keys: KeyStub("test-project-key"),
            requestPermission: { true },
            canStartRecording: { false },
            startRecording: {
                Issue.record("Recording began while Toastty was not active.")
                return CaptureStub()
            },
            transcribe: { _, _ in
                Issue.record("No recording should have been uploaded.")
                throw CoordinatorDictationError.serviceUnavailable
            }
        )
        dictation.toggle { _ in Issue.record("No clip was recorded.") }
        #expect(dictation.phase == .requestingPermission)
        try await waitFor { dictation.phase == .idle }
    }

    @Test func stoppingUploadsOnceAndAppendsToTheCurrentDraft() async throws {
        let capture = CaptureStub()
        let service = UploadStub()
        let dictation = makeDictation(record: { capture }, transcribe: { try await service.transcribe($0, $1) })
        var draft = "Keep the task link: [Task](toastty://task/example)"
        var insertions = 0
        let insert: @MainActor (String) -> Void = { transcript in
            insertions += 1
            draft = CoordinatorDictation.appending(transcript, to: draft)
        }
        dictation.toggle(onTranscript: insert)
        try await waitFor { dictation.phase == .recording }
        #expect(dictation.isBusy)
        #expect(capture.finished == 0)
        let requestsBeforeStop = await service.requests
        #expect(requestsBeforeStop.isEmpty)
        dictation.toggle(onTranscript: insert)
        #expect(dictation.phase == .transcribing)
        #expect(capture.finished == 1)
        dictation.toggle(onTranscript: insert)
        draft += "\nNew text while waiting."
        try await waitFor { await service.requests.count == 1 }
        await service.reply(with: "  Run the tests. ")
        try await waitFor { dictation.phase == .idle }
        #expect(insertions == 1)
        #expect(draft == "Keep the task link: [Task](toastty://task/example)\nNew text while waiting. Run the tests.")
        let requests = await service.requests
        #expect(requests == [.init(clip: CaptureStub.clip, key: "test-project-key")])
    }

    @Test func cancellingWhileRecordingDiscardsTheClipWithoutUploading() async throws {
        let capture = CaptureStub()
        let dictation = makeDictation(record: { capture }, transcribe: { _, _ in
            Issue.record("A discarded recording was sent to OpenAI.")
            throw CoordinatorDictationError.serviceUnavailable
        })
        dictation.toggle { _ in Issue.record("A discarded clip changed the draft.") }
        try await waitFor { dictation.phase == .recording }
        dictation.cancel()
        #expect(dictation.phase == .idle)
        #expect(capture.discarded == 1)
        #expect(capture.finished == 0)
    }

    @Test func reachingTheRecordingLimitStopsAndTranscribesTheClip() async throws {
        let capture = CaptureStub()
        let dictation = CoordinatorDictation(
            keys: KeyStub("test-project-key"),
            requestPermission: { true },
            startRecording: { capture },
            recordingLimit: .zero,
            transcribe: { _, _ in "Stopped at the limit." }
        )
        var transcript: String?
        dictation.toggle { transcript = $0 }
        try await waitFor { transcript != nil }
        #expect(transcript == "Stopped at the limit.")
        #expect(dictation.phase == .idle)
        #expect(capture.finished == 1)
    }

    @Test func cancellingAnUploadIgnoresItsLateResultAndAllowsAnotherRecording() async throws {
        let service = UploadStub()
        let dictation = makeDictation(transcribe: { try await service.transcribe($0, $1) })
        var transcripts: [String] = []
        let receive: @MainActor (String) -> Void = { transcripts.append($0) }
        dictation.toggle(onTranscript: receive)
        try await waitFor { dictation.phase == .recording }
        dictation.toggle(onTranscript: receive)
        try await waitFor { await service.requests.count == 1 }
        dictation.cancel()
        #expect(!dictation.isBusy)
        await service.reply(with: "Discarded clip")

        dictation.toggle(onTranscript: receive)
        try await waitFor { dictation.phase == .recording }
        dictation.toggle(onTranscript: receive)
        try await waitFor { await service.requests.count == 2 }
        await service.reply(with: "Keep this clip")
        try await waitFor { dictation.phase == .idle }
        #expect(transcripts == ["Keep this clip"])
    }

    @Test func rejectedKeyShowsAnErrorWithoutChangingTheDraft() async throws {
        let dictation = makeDictation(transcribe: { _, _ in throw CoordinatorDictationError.keyRejected })
        dictation.toggle { _ in Issue.record("A failed clip changed the draft.") }
        try await waitFor { dictation.phase == .recording }
        dictation.toggle { _ in Issue.record("A failed clip changed the draft.") }
        try await waitFor { dictation.error == .keyRejected }
        #expect(dictation.phase == .idle)
        try dictation.saveKey("replacement-key")
        #expect(dictation.error == nil)
    }

    @Test func appendingHandlesEmptyDraftsAndPreservesWhitespace() {
        #expect(CoordinatorDictation.appending(" Add tests. ", to: "") == "Add tests.")
        #expect(CoordinatorDictation.appending("Add tests.", to: "Checklist:\n") == "Checklist:\nAdd tests.")
        #expect(CoordinatorDictation.appending(" \n ", to: "Keep draft. ") == "Keep draft. ")
    }

    private func makeDictation(
        keys: KeyStub = KeyStub("test-project-key"),
        permission: @escaping @MainActor () async -> Bool = { true },
        record: @escaping @MainActor () throws -> any CoordinatorAudioRecording = { CaptureStub() },
        transcribe: @escaping @Sendable (Data, String) async throws -> String = { _, _ in
            Issue.record("No transcription request was expected.")
            throw CoordinatorDictationError.serviceUnavailable
        }
    ) -> CoordinatorDictation {
        CoordinatorDictation(keys: keys, requestPermission: permission, startRecording: record, transcribe: transcribe)
    }

    private func waitFor(_ predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await predicate())
    }

    private final class KeyStub: DictationKeyStoring {
        var key: String?

        init(_ key: String? = nil) { self.key = key }
        func read() throws -> String? { key }
        func save(_ key: String) throws { self.key = key }
        func remove() throws { key = nil }
    }

    private final class CaptureStub: CoordinatorAudioRecording {
        nonisolated static let clip = Data([1, 2, 3])
        var finished = 0
        var discarded = 0

        func finish() throws -> Data {
            finished += 1
            return Self.clip
        }

        func discard() { discarded += 1 }
    }

    private actor UploadStub {
        struct Request: Equatable, Sendable {
            let clip: Data
            let key: String
        }

        private(set) var requests: [Request] = []
        private var continuation: CheckedContinuation<String, Never>?

        func transcribe(_ clip: Data, _ key: String) async throws -> String {
            requests.append(.init(clip: clip, key: key))
            return await withCheckedContinuation { continuation = $0 }
        }

        func reply(with transcript: String) {
            continuation?.resume(returning: transcript)
            continuation = nil
        }
    }
}

struct OpenAIDictationClientTests {
    @Test func transportCollectsAJSONReplyAndRejectsOversizedOrUnauthorizedReplies() async throws {
        let clip = Data([1, 2, 3])
        let session = OpenAIDictationClient.makeSession(protocolClasses: [DictationReplyStub.self])
        #expect(try await OpenAIDictationClient.transcribe(clip, key: "test-key", session: session) == "A draft.")
        await #expect(throws: CoordinatorDictationError.keyRejected) {
            try await OpenAIDictationClient.transcribe(clip, key: "stub-unauthorized", session: session)
        }
        await #expect(throws: CoordinatorDictationError.serviceUnavailable) {
            try await OpenAIDictationClient.transcribe(clip, key: "stub-oversized", session: session)
        }
    }

    @Test func requestUsesThePublicAudioEndpointAndOnlyIncludesTheClipAndModel() throws {
        let clip = Data([1, 255, 3])
        let request = try OpenAIDictationClient.request(for: clip, key: "test-project-key")
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-project-key")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        let prefix = "multipart/form-data; boundary="
        try #require(contentType.hasPrefix(prefix))
        let boundary = String(contentType.dropFirst(prefix.count))
        var body = Data((
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\ngpt-transcribe\r\n"
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.m4a\"\r\n"
            + "Content-Type: audio/mp4\r\n\r\n"
        ).utf8)
        body.append(clip)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        #expect(request.httpBody == body)
    }

    @Test func refusesEmptyAndOversizedClipsAndMalformedKeys() {
        #expect(throws: CoordinatorDictationError.noAudio) {
            try OpenAIDictationClient.request(for: Data(), key: "test-project-key")
        }
        #expect(throws: CoordinatorDictationError.clipTooLarge) {
            try OpenAIDictationClient.request(
                for: Data(count: OpenAIDictationClient.maximumClipBytes + 1), key: "test-project-key"
            )
        }
        #expect(throws: CoordinatorDictationError.keyInvalid) {
            try OpenAIDictationClient.request(for: Data([1]), key: "key\r\nAnother-Header: value")
        }
    }

    @Test func decodesTranscriptsAndUsesBoundedUserFacingErrors() throws {
        #expect(try OpenAIDictationClient.transcript(from: Data(#"{"text":" Bonjour! ","languages":[{"code":"fr"}]}"#.utf8))
            == "Bonjour!")
        #expect(throws: CoordinatorDictationError.noSpeech) {
            try OpenAIDictationClient.transcript(from: Data(#"{"text":"  "}"#.utf8))
        }
        #expect(throws: CoordinatorDictationError.serviceUnavailable) {
            try OpenAIDictationClient.transcript(from: Data(#"{"unrecognized":"field"}"#.utf8))
        }
        #expect(throws: CoordinatorDictationError.keyRejected) { try OpenAIDictationClient.checkStatus(401) }
        #expect(throws: CoordinatorDictationError.keyRejected) { try OpenAIDictationClient.checkStatus(403) }
        #expect(throws: CoordinatorDictationError.rateLimited) { try OpenAIDictationClient.checkStatus(429) }
        #expect(throws: CoordinatorDictationError.serviceUnavailable) { try OpenAIDictationClient.checkStatus(307) }
    }
}

private final class DictationReplyStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "Authorization")
        let status = key == "Bearer stub-unauthorized" ? 401 : 200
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
