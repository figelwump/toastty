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

    @Test func liveWordsShowWhileRecordingAndTheLiveTranscriptReplacesThem() async throws {
        let capture = CaptureStub()
        let live = LiveStub()
        let dictation = makeDictation(record: { capture }, live: live)
        var transcripts: [String] = []
        dictation.toggle { transcripts.append($0) }
        try await waitFor { dictation.phase == .recording }
        #expect(dictation.isLive)
        #expect(live.keys == ["test-project-key"])
        capture.sink?(Data([1, 2]))
        #expect(live.audio == Data([1, 2]))
        live.send(.text("Run the"))
        try await waitFor { dictation.liveTranscript == "Run the" }
        live.send(.text("Run the tests"))
        try await waitFor { dictation.liveTranscript == "Run the tests" }

        dictation.toggle { transcripts.append($0) }
        #expect(dictation.phase == .transcribing)
        #expect(capture.finished == 1)
        try await waitFor { live.finishing }
        live.send(.text("Run the tests now"))
        try await waitFor { dictation.liveTranscript == "Run the tests now" }
        live.complete(.success("Run the tests now."))
        try await waitFor { dictation.phase == .idle }
        #expect(transcripts == ["Run the tests now."])
        #expect(dictation.liveTranscript.isEmpty)
        #expect(!dictation.isLive)
    }

    @Test func aFailedLiveTranscriptionStillTranscribesTheWholeClip() async throws {
        let live = LiveStub()
        let service = UploadStub()
        let dictation = makeDictation(transcribe: { try await service.transcribe($0, $1) }, live: live)
        var transcripts: [String] = []
        dictation.toggle { transcripts.append($0) }
        try await waitFor { dictation.phase == .recording }
        live.send(.text("Partial"))
        live.send(.failed)
        try await waitFor { !dictation.isLive }
        dictation.toggle { transcripts.append($0) }
        try await waitFor { await service.requests.count == 1 }
        #expect(!live.finishing)
        await service.reply(with: "The whole clip.")
        try await waitFor { dictation.phase == .idle }
        #expect(transcripts == ["The whole clip."])
        #expect(dictation.liveTranscript.isEmpty)
        #expect(live.cancelled)
    }

    @Test func aLiveTranscriptThatNeverCompletesFallsBackToTheWholeClip() async throws {
        let live = LiveStub()
        let dictation = makeDictation(transcribe: { clip, _ in
            #expect(clip == CaptureStub.clip)
            return "From the clip."
        }, live: live)
        var transcripts: [String] = []
        dictation.toggle { transcripts.append($0) }
        try await waitFor { dictation.phase == .recording }
        dictation.toggle { transcripts.append($0) }
        try await waitFor { live.finishing }
        live.complete(.failure(.serviceUnavailable))
        try await waitFor { dictation.phase == .idle }
        #expect(transcripts == ["From the clip."])
    }

    @Test func cancellingEndsTheLiveTranscriptionAndIgnoresItsLateWords() async throws {
        let capture = CaptureStub()
        let live = LiveStub()
        let dictation = makeDictation(record: { capture }, live: live)
        dictation.toggle { _ in Issue.record("A cancelled recording changed the draft.") }
        try await waitFor { dictation.phase == .recording }
        live.send(.text("Discard me"))
        try await waitFor { dictation.liveTranscript == "Discard me" }
        dictation.cancel()
        #expect(live.cancelled)
        #expect(capture.discarded == 1)
        #expect(dictation.liveTranscript.isEmpty)
        live.send(.text("Discard me too"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(dictation.liveTranscript.isEmpty)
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
        },
        live: LiveStub? = nil
    ) -> CoordinatorDictation {
        var startLive: CoordinatorDictation.LiveStarter?
        if let live { startLive = { key, onUpdate in live.start(key: key, onUpdate: onUpdate) } }
        return CoordinatorDictation(
            keys: keys, requestPermission: permission, startRecording: record, transcribe: transcribe,
            startLive: startLive
        )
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
        var sink: (@Sendable (Data) -> Void)?

        func finish() throws -> Data {
            finished += 1
            return Self.clip
        }

        func discard() { discarded += 1 }

        func streamAudio(to sink: @escaping @Sendable (Data) -> Void) { self.sink = sink }
    }

    private final class LiveStub: CoordinatorLiveTranscription, @unchecked Sendable {
        private let lock = NSLock()
        private var onUpdate: (@Sendable (CoordinatorLiveUpdate) -> Void)?
        private var waiter: CheckedContinuation<String, any Error>?
        private var _keys: [String] = []
        private var _audio = Data()
        private var _finishing = false
        private var _cancelled = false

        var keys: [String] { lock.withLock { _keys } }
        var audio: Data { lock.withLock { _audio } }
        var finishing: Bool { lock.withLock { _finishing } }
        var cancelled: Bool { lock.withLock { _cancelled } }

        func start(key: String, onUpdate: @escaping @Sendable (CoordinatorLiveUpdate) -> Void) -> LiveStub {
            lock.withLock {
                _keys.append(key)
                self.onUpdate = onUpdate
            }
            return self
        }

        func send(_ update: CoordinatorLiveUpdate) { lock.withLock { onUpdate }?(update) }

        func complete(_ result: Result<String, CoordinatorDictationError>) {
            lock.withLock {
                let waiter = self.waiter
                self.waiter = nil
                return waiter
            }?.resume(with: result)
        }

        func append(_ pcm: Data) { lock.withLock { _audio.append(pcm) } }

        func finish() async throws -> String {
            try await withCheckedThrowingContinuation { waiter in
                lock.withLock {
                    _finishing = true
                    self.waiter = waiter
                }
            }
        }

        func cancel() {
            lock.withLock {
                _cancelled = true
                let waiter = self.waiter
                self.waiter = nil
                return waiter
            }?.resume(throwing: CoordinatorDictationError.serviceUnavailable)
        }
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

    @Test func liveSessionReadsOpenAIEventsAndSendsOnlyAudioAndTheModel() throws {
        #expect(OpenAILiveDictation.event(from: #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_1","content_index":0,"delta":" Hello,"}"#)
            == .delta(" Hello,"))
        #expect(OpenAILiveDictation.event(from: #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"Hello, world."}"#)
            == .completed("Hello, world."))
        #expect(OpenAILiveDictation.event(from: #"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_1","error":{}}"#)
            == .failed)
        #expect(OpenAILiveDictation.event(from: #"{"type":"error","error":{"message":"Invalid model"}}"#) == .failed)
        #expect(OpenAILiveDictation.event(from: #"{"type":"session.updated","session":{}}"#) == nil)
        #expect(OpenAILiveDictation.event(from: "not json") == nil)

        #expect(OpenAILiveDictation.endpoint.absoluteString == "wss://api.openai.com/v1/realtime?intent=transcription")
        let update = try #require(
            JSONSerialization.jsonObject(with: Data(OpenAILiveDictation.sessionUpdate.utf8)) as? [String: Any]
        )
        let session = try #require(update["session"] as? [String: Any])
        let input = try #require((session["audio"] as? [String: Any])?["input"] as? [String: Any])
        #expect(update["type"] as? String == "session.update")
        #expect(session["type"] as? String == "transcription")
        #expect((input["format"] as? [String: Any])?["rate"] as? Int == OpenAILiveDictation.sampleRate)
        #expect((input["transcription"] as? [String: Any])?["model"] as? String == OpenAILiveDictation.model)
        #expect(input["turn_detection"] is NSNull)

        let pcm = Data([0, 1, 254, 255])
        let append = try #require(
            JSONSerialization.jsonObject(with: Data(OpenAILiveDictation.appendMessage(pcm).utf8)) as? [String: String]
        )
        #expect(append == ["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
        #expect(throws: CoordinatorDictationError.keyInvalid) {
            try OpenAILiveDictation(key: "key\r\nAnother-Header: value") { _ in }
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
