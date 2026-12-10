@testable import ToasttyApp
@testable import CoreState
import Foundation
import RemoteProtocol
import Testing

/// A quit or a crash during a turn of the coordinator's direct session.
/// Toastty saves each message that the process got until its turn ends.
/// The next start of the conversation reads them against Claude's
/// transcript: the chat says which turn was cut off, and a message that
/// Claude never took waits, paused, for the user.
@Suite(.serialized)
struct CoordinatorCutOffTurnTests {
    // MARK: - After a relaunch

    /// A phone's message that Claude never took has the ID of a message
    /// that waits on the Mac. The recovery keeps both: Remove on the
    /// phone's row leaves the Mac's message and its files.
    @MainActor
    @Test func anUntakenPhoneMessageTakesNothingFromTheMacsMessageWithItsID() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        let notes = URL(filePath: fixture.conversations.runtimeHome).appending(path: "notes.txt", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: notes)
        let macID = UUID()
        let copy = try #require(try fixture.controller.attachments.stage([notes], messageID: macID).first)
        let transcript = URL(filePath: fixture.conversations.runtimeHome).appendingPathComponent("native-direct.jsonl")
        try Data().write(to: transcript)
        try CoordinatorWorkspaceRecord(
            workspaceID: workspaceID,
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: transcript.path,
                scopedWorkspaceIDs: nil,
                messagesInTurn: [
                    .init(id: macID.uuidString, messageID: "uuid-phone", text: "From the phone", byUser: true),
                    .init(id: "phone-file", messageID: "uuid-file", text: "Names the upload", byUser: true),
                ]
            )
        ).save(to: try #require(fixture.workspaceFileURL))
        // The Mac's message waits after a quit that interrupted its typing.
        try CoordinatorQueueSnapshot(
            workspaceID: workspaceID,
            queued: [],
            paused: [.init(
                id: macID.uuidString, text: "From the Mac", typingWasInterrupted: true, attachmentFolders: [macID.uuidString]
            )],
            deviceQueued: [.init(id: "phone-file", text: "With a file", files: [.init(path: notes.path, name: "photo.txt")])]
        ).save(to: try #require(fixture.queueFileURL))

        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.pausedEntries.map(\.originalID) == [macID.uuidString, "phone-file", nil])
        #expect(fixture.controller.pausedEntries.map(\.text).first == "From the phone")
        #expect(fixture.controller.pausedEntries.map(\.text).last == "From the Mac")

        // The phone's message with a file names the copy that it owns.
        let withFile = fixture.controller.pausedEntries[1]
        let phoneCopy = URL(filePath: try #require(CoordinatorMessageHeader.attachedFiles(in: withFile.text)?.paths.first))
        #expect(phoneCopy.lastPathComponent == "photo.txt")
        let phoneFolder = try #require(fixture.controller.attachments.folderName(of: phoneCopy))
        #expect(withFile.attachmentFolders == [phoneFolder])
        _ = try fixture.controller.removeQueuedEntry(id: withFile.id, discardingAttachments: true)
        #expect(FileManager.default.fileExists(atPath: phoneCopy.path) == false)

        let phones = try #require(fixture.controller.pausedEntries.first)
        #expect(try fixture.controller.removeQueuedEntry(id: phones.id, discardingAttachments: true) == phones)
        #expect(fixture.controller.pausedEntries.map(\.id) == [macID.uuidString])
        #expect(fixture.controller.attachments.isStagedCopy(copy))
        _ = try fixture.controller.removeQueuedEntry(id: macID.uuidString, discardingAttachments: true)
        #expect(FileManager.default.fileExists(atPath: copy.path) == false)
    }

    @MainActor
    @Test func aQuitDuringADirectTurnLeavesTheCutOffTurnAndTheUntakenMessagesToTheUser() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        let queueFile = try #require(fixture.queueFileURL)
        let recordFile = try #require(fixture.workspaceFileURL)
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }

        // Claude took the first message and began its answer. The kill cut
        // the transcript's last line short: the steer's record never
        // finished, so Claude never took it.
        let transcript = URL(filePath: fixture.conversations.runtimeHome).appendingPathComponent("native-direct.jsonl")
        try Data(#"""
        {"type":"user","uuid":"uuid-taken","message":{"role":"user","content":"Summarize the open pull requests"}}
        {"type":"assistant","uuid":"a1","parentUuid":"uuid-taken","message":{"role":"assistant","content":[{"type":"text","text":"Looking"}]}}
        {"type":"user","uuid":"uuid-steer","message":{"role":"us
        """#.utf8).write(to: transcript)
        let messagesInTurn: [CoordinatorWorkspaceRecord.UnfinishedMessage] = [
            .init(id: "mac-1", messageID: "uuid-taken", text: "Summarize the open pull requests", byUser: true),
            .init(
                id: "mac-steer", messageID: "uuid-steer", text: "Only the ones of this week", byUser: true,
                attachmentFolders: ["steer-files"]
            ),
            .init(id: "phone-1", messageID: "uuid-phone", text: "And the failing checks", byUser: true),
        ]
        try CoordinatorWorkspaceRecord(
            workspaceID: workspaceID,
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: transcript.path,
                scopedWorkspaceIDs: nil,
                messagesInTurn: messagesInTurn
            )
        ).save(to: recordFile)
        // "Steer now" was typing the steer from the paused queue.
        try CoordinatorQueueSnapshot(
            workspaceID: workspaceID,
            queued: [],
            paused: [.init(id: "mac-steer", text: "Only the ones of this week", attachmentFolders: ["steer-files"])],
            typingEntryID: "mac-steer"
        ).save(to: queueFile)

        fixture.relaunch()
        #expect(fixture.controller.hasInterruptedEntry)
        fixture.controller.recoverDirectTurnForTesting(resumes: true)

        // Claude took the first message, so its turn was cut off. The other
        // two never reached the conversation: they wait, paused, in the
        // order they were sent, and nothing is sent again.
        #expect(fixture.controller.cutOffMessage?.id == "mac-1")
        #expect(fixture.controller.pausedEntries.map(\.text) == ["Only the ones of this week", "And the failing checks"])
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.quitBeforeTaken && $0.typingWasInterrupted == false })
        // Under new IDs: the conversation refuses one that it took in this
        // run. The steer keeps the folder of its files.
        #expect(Set(fixture.controller.pausedEntries.map(\.id)).isDisjoint(with: ["mac-steer", "phone-1"]))
        #expect(fixture.controller.pausedEntries.map(\.attachmentFolders) == [["steer-files"], []])
        #expect(fixture.controller.hasInterruptedEntry == false)
        let saved = try #require(CoordinatorWorkspaceRecord.load(from: recordFile)?.directSession)
        #expect(saved.messagesInTurn == nil)
        #expect(saved.cutOffMessage?.id == "mac-1")
        #expect(CoordinatorQueueSnapshot.load(from: queueFile)?.paused.map(\.quitBeforeTaken) == [true, true])

        // A second quit came after the queue's save and before the record's:
        // the next recovery finds its copies and makes no others.
        var interrupted = try #require(CoordinatorWorkspaceRecord.load(from: recordFile))
        interrupted.directSession?.messagesInTurn = messagesInTurn
        try interrupted.save(to: recordFile)
        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.pausedEntries.map(\.text) == ["Only the ones of this week", "And the failing checks"])

        // The chat of a direct session says so, and marks each message
        // that Claude never took.
        let conversations = fixture.conversations
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        fixture.chat.show(panelID: fixture.panelID)
        let cutOffNotice = CoordinatorChatModel.Notice.turnCutOff(message: "Summarize the open pull requests", agent: .claude)
        try await fixture.waitUntil("the cut-off turn's notice") { fixture.chat.notice == cutOffNotice }
        if #available(macOS 15.0, *) {
            #expect(CoordinatorChatView.text(for: cutOffNotice).contains("Toastty or Claude Code quit during it"))
        }
        let notSent = "Not sent: Toastty or Claude Code quit before the coordinator took this message, "
            + "so the conversation does not have it. Send it, edit it, or remove it."
        #expect(CoordinatorChatModel.quitBeforeTakenWarning(agentName: "Claude Code") == notSent)
        #expect(Self.warnings(fixture.chat) == [notSent, notSent])
        #expect(session.written.isEmpty)

        // A second relaunch keeps both.
        fixture.relaunch()
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the notice after a second relaunch") { fixture.chat.notice == cutOffNotice }
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.quitBeforeTaken })
        #expect(session.written.isEmpty)

        // Send Again sends the cut-off message as a new message, once, and
        // the notice goes.
        fixture.chat.sendCutOffMessageAgain()
        try await fixture.waitUntil("the message sent again") { session.written.count == 1 }
        #expect(session.written.first?.contains("Summarize the open pull requests") == true)
        #expect(fixture.chat.notice == nil)
        #expect(CoordinatorWorkspaceRecord.load(from: recordFile)?.directSession?.cutOffMessage == nil)
        #expect(fixture.controller.pausedEntries.count == 2)

        // Send next lets the paused messages go as any others.
        fixture.chat.perform(.resume)
        #expect(fixture.controller.pausedEntries.isEmpty)
        #expect((fixture.controller.queuedEntries.map(\.quitBeforeTaken)).allSatisfy { $0 == false })
    }

    /// The cleanup at launch removes old attachments. It keeps the ones that
    /// only a message in the direct session's record names: the message
    /// whose turn a quit cut off, and one that Claude never took.
    @MainActor
    @Test func theCleanupAtLaunchKeepsTheFilesOfMessagesThatAQuitCutOff() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        let taken = try Self.oldAttachment(fixture)
        let untaken = try Self.oldAttachment(fixture)
        // Sent again after an earlier quit: it names the files and owns no
        // folder.
        let named = try Self.oldAttachment(fixture)
        let finished = try Self.oldAttachment(fixture)
        try Self.saveRecord(fixture, messagesInTurn: [
            .init(id: "mac-1", messageID: "uuid-taken", text: "Look at this", byUser: true, attachmentFolders: [taken.folder]),
            .init(id: "mac-2", messageID: "uuid-steer", text: "And at this", byUser: true, attachmentFolders: [untaken.folder]),
            .init(
                id: "mac-3", messageID: "uuid-named", text: "And `\(named.copy.path(percentEncoded: false))`", byUser: true,
                attachmentFolders: []
            ),
        ])

        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        // A later launch, while the notice and the paused messages wait.
        fixture.relaunch()

        #expect(fixture.controller.cutOffMessage?.id == "mac-1")
        #expect(fixture.controller.pausedEntries.map(\.attachmentFolders) == [[untaken.folder], []])
        #expect(fixture.controller.attachments.isStagedCopy(taken.copy))
        #expect(fixture.controller.attachments.isStagedCopy(untaken.copy))
        #expect(fixture.controller.attachments.isStagedCopy(named.copy))
        #expect(fixture.controller.attachments.isStagedCopy(finished.copy) == false)
    }

    /// Send Again saves the new message in the queue file, and then saves
    /// the record without the notice. After a quit between the two, the
    /// message waits once and the notice does not offer it again. Remove
    /// leaves its files: the conversation has the first message, which
    /// names them.
    @MainActor
    @Test func aMessageSentAgainIsNotOfferedASecondTimeAfterAQuit() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true)
        defer { fixture.tearDown() }
        let recordFile = try #require(fixture.workspaceFileURL)
        try fixture.startTurn(1, userText: "Check the tasks")
        try await fixture.waitUntil("the running turn") { fixture.controller.promptIsOpenForTesting == false }
        let attached = try Self.oldAttachment(fixture)
        let text = "Look at `\(attached.copy.path(percentEncoded: false))`"
        try Self.saveRecord(fixture, cutOffMessage: .init(
            id: "mac-1", messageID: "uuid-taken", text: text, byUser: true, attachmentFolders: [attached.folder]
        ))
        fixture.relaunch()
        let beforeTheSecondWrite = try #require(CoordinatorWorkspaceRecord.load(from: recordFile))
        #expect(beforeTheSecondWrite.directSession?.cutOffMessage?.id == "mac-1")

        try fixture.controller.sendCutOffMessageAgain()
        #expect(fixture.controller.queuedEntries.map(\.text) == [text])
        try beforeTheSecondWrite.save(to: recordFile)
        fixture.relaunch()

        #expect(fixture.controller.queuedEntries.map(\.text) == [text])
        #expect(fixture.controller.cutOffMessage == nil)
        #expect(CoordinatorWorkspaceRecord.load(from: recordFile)?.directSession?.cutOffMessage == nil)

        let waiting = try #require(fixture.controller.queuedEntries.first)
        _ = try fixture.controller.removeQueuedEntry(id: waiting.id, discardingAttachments: true)
        #expect(fixture.controller.attachments.isStagedCopy(attached.copy))
    }

    /// The queue file cannot be written when a recovery puts a message into
    /// the queue. The record keeps the message until the file holds it, or
    /// until the user removes it.
    @MainActor
    @Test func aRecoveredMessageStaysInTheRecordUntilTheQueueIsSaved() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        let recordFile = try #require(fixture.workspaceFileURL)
        let queueFile = try #require(fixture.queueFileURL)
        try Self.saveRecord(fixture, messagesInTurn: [
            .init(id: "mac-1", messageID: "uuid-taken", text: "Summarize the open pull requests", byUser: true),
            .init(id: "mac-2", messageID: "uuid-steer", text: "Only the ones of this week", byUser: true),
            .init(id: "mac-3", messageID: "uuid-third", text: "And the failing checks", byUser: true),
        ])
        // A folder in the file's place: no save can replace it.
        try FileManager.default.createDirectory(at: queueFile, withIntermediateDirectories: true)

        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.pausedEntries.map(\.text) == ["Only the ones of this week", "And the failing checks"])
        // The next change of the conversation writes the record again.
        fixture.controller.dismissCutOffMessage()

        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.pausedEntries.map(\.text) == ["Only the ones of this week", "And the failing checks"])
        #expect(fixture.controller.cutOffMessage == nil)

        // A removed message does not come back.
        let first = try #require(fixture.controller.pausedEntries.first)
        _ = try fixture.controller.removeQueuedEntry(id: first.id, discardingAttachments: true)
        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.pausedEntries.map(\.text) == ["And the failing checks"])

        // The next save of the queue works: the file holds the message, and
        // the record lets go of it.
        try FileManager.default.removeItem(at: queueFile)
        fixture.controller.noteDeviceQueuedMessages([.init(id: "phone-1", text: "From the phone")])
        #expect(CoordinatorQueueSnapshot.load(from: queueFile)?.paused.map(\.text) == ["And the failing checks"])
        #expect(CoordinatorWorkspaceRecord.load(from: recordFile)?.directSession?.messagesInTurn == nil)
    }

    /// The queue file lists a message under its first ID, and cannot be
    /// written when a recovery gives the message a new one. Remove keeps the
    /// message and its files: a relaunch would bring it back.
    @MainActor
    @Test func aRecoveredMessageKeepsItsFilesWhenItsRemoveCannotBeSaved() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        let queueFile = try #require(fixture.queueFileURL)
        let savedFolder = queueFile.deletingLastPathComponent()
        let attached = try Self.oldAttachment(fixture)
        try Self.saveRecord(fixture, messagesInTurn: [
            .init(id: "mac-1", messageID: "uuid-steer", text: "Look at this", byUser: true, attachmentFolders: [attached.folder]),
        ])
        try CoordinatorQueueSnapshot(
            workspaceID: try #require(fixture.store.state.coordinatorWorkspaceID),
            queued: [],
            paused: [.init(id: "mac-1", text: "Look at this", attachmentFolders: [attached.folder])],
            typingEntryID: "mac-1"
        ).save(to: queueFile)
        fixture.relaunch()

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: savedFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: savedFolder.path) }
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        let recovered = try #require(fixture.controller.pausedEntries.first)
        #expect(recovered.originalID == "mac-1")
        #expect(throws: CoordinatorError.self) {
            _ = try fixture.controller.removeQueuedEntry(id: recovered.id, discardingAttachments: true)
        }
        #expect(fixture.controller.pausedEntries == [recovered])
        #expect(fixture.controller.attachments.isStagedCopy(attached.copy))

        // Once the files can be written, Remove takes the message and its
        // files, and a relaunch does not bring it back.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: savedFolder.path)
        _ = try fixture.controller.removeQueuedEntry(id: recovered.id, discardingAttachments: true)
        #expect(fixture.controller.attachments.isStagedCopy(attached.copy) == false)
        fixture.relaunch()
        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.pausedEntries.isEmpty)
    }

    /// A phone's message with a file went straight to the direct session, so
    /// its text names the phone's upload. After a quit, the upload stays
    /// while the message waits for the user: before the recovery, with the
    /// paused messages and in the cut-off turn's notice. After that it goes
    /// with the other old uploads.
    @MainActor
    @Test func anUploadStaysWhileARecoveredPhoneMessageNamesIt() async throws {
        let fixture = try CoordinatorChatFixture(
            pairsNativeDevice: true, savesQueue: true, savesWorkspaceRecord: true, agent: .claude
        )
        defer { fixture.tearDown() }
        let conversations = fixture.conversations
        conversations.enableGateway()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)

        let uploadsFolder = conversations.service.attachmentStoreDirectoryURL
        func uploads() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: uploadsFolder.path))
        }
        let conversationID = try await fixture.waitFor("the conversation") { fixture.chat.summary?.conversationID }
        func send(_ id: String, epoch: RemoteInputEpoch) async throws -> RemoteMessageSendResult? {
            try await conversations.gatewaySendWithAttachments(RemoteMessageSendRequest(
                conversationID: conversationID, clientRequestID: id, expectedInputEpoch: epoch,
                text: "Read \(id)", attachments: [.init(filename: "\(id).txt", data: Data(id.utf8))]
            ), credential: conversations.nativeCredential)
        }
        var usedEpoch: RemoteInputEpoch?
        /// The phone sends a message with a file, and its turn ends. Returns
        /// the text that Claude got and the folder of the upload it names.
        func sendFromPhone(_ id: String) async throws -> (text: String, upload: String) {
            let before = (try? uploads()) ?? []
            let epoch = try await fixture.waitFor("the next open prompt") {
                let summary = conversations.service.facadeSessionList(at: .now).conversations
                    .first { $0.conversationID == conversationID }
                guard case .openPrompt(let epoch)? = summary?.inputAvailability,
                      epoch != usedEpoch else { return nil as RemoteInputEpoch? }
                return epoch
            }
            usedEpoch = epoch
            let result = try await send(id, epoch: epoch)
            #expect(result == .accepted(epoch: epoch))
            let text = try #require((try session.lastWritten()["message"] as? [String: Any])?["content"] as? String)
            let upload = try #require(try uploads().subtracting(before).first)
            #expect(text.contains(uploadsFolder.appendingPathComponent(upload).path + "/"))
            let messageID = try session.lastMessageID()
            session.agentWrites(#"{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}"#)
            session.agentWrites(#"{"type":"user","uuid":"\#(messageID)","isReplay":true,"message":{"role":"user","content":"Hi"}}"#)
            session.agentWrites(#"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","user_message_uuids":["\#(messageID)"]}"#)
            return (text, upload)
        }
        let cutOff = try await sendFromPhone("cut-off")
        let untaken = try await sendFromPhone("untaken")
        _ = try await sendFromPhone("finished")
        let staleEpoch = try #require(usedEpoch)
        func passSevenDays() throws {
            for upload in try uploads() {
                try FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(-RemoteMessageAttachmentStore.retention - 60)],
                    ofItemAtPath: uploadsFolder.appendingPathComponent(upload).path
                )
            }
        }
        /// The phone uploads another file, which removes the old uploads.
        /// The Mac refuses that message, because its prompt is gone, and
        /// deletes its file.
        func removeOldUploads() async throws {
            guard case .rejected = try await send(UUID().uuidString, epoch: staleEpoch) else {
                Issue.record("Expected the Mac to refuse the message")
                return
            }
        }

        // Toastty quit during the turn of the first two messages. Claude
        // took the first one.
        try Self.saveRecord(fixture, messagesInTurn: [
            .init(id: "cut-off", messageID: "uuid-taken", text: cutOff.text, byUser: true),
            .init(id: "untaken", messageID: "uuid-untaken", text: untaken.text, byUser: true),
        ])
        fixture.relaunch()
        conversations.service.installCoordinatorQueue(from: fixture.controller)
        try passSevenDays()
        try await removeOldUploads()
        #expect(try uploads() == [cutOff.upload, untaken.upload])

        fixture.controller.recoverDirectTurnForTesting(resumes: true)
        #expect(fixture.controller.cutOffMessage?.text == cutOff.text)
        #expect(fixture.controller.pausedEntries.map(\.text) == [untaken.text])
        try passSevenDays()
        try await removeOldUploads()
        #expect(try uploads() == [cutOff.upload, untaken.upload])

        // No message waits any more. The files stay 7 days more: the user
        // can have the message in the chat's field, to edit it.
        try passSevenDays()
        fixture.controller.dismissCutOffMessage()
        let waiting = try #require(fixture.controller.pausedEntries.first)
        _ = try fixture.controller.removeQueuedEntry(id: waiting.id)
        try await removeOldUploads()
        #expect(try uploads() == [cutOff.upload, untaken.upload])
        try passSevenDays()
        try await removeOldUploads()
        #expect(try uploads().isEmpty)
    }

    /// An attached file in a folder of its own that is older than the time
    /// that Toastty keeps one.
    @MainActor
    private static func oldAttachment(_ fixture: CoordinatorChatFixture) throws -> (copy: URL, folder: String) {
        let source = URL(filePath: fixture.conversations.runtimeHome).appending(path: "notes.txt", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: source)
        let id = UUID()
        let copy = try #require(try fixture.controller.attachments.stage([source], messageID: id).first)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-CoordinatorAttachments.retention - 60)],
            ofItemAtPath: copy.deletingLastPathComponent().path
        )
        return (copy, id.uuidString)
    }

    /// Saves what a direct session of Claude left at a quit. Claude's
    /// transcript has only the message `uuid-taken`.
    @MainActor
    private static func saveRecord(
        _ fixture: CoordinatorChatFixture,
        messagesInTurn: [CoordinatorWorkspaceRecord.UnfinishedMessage]? = nil,
        cutOffMessage: CoordinatorWorkspaceRecord.UnfinishedMessage? = nil
    ) throws {
        let transcript = URL(filePath: fixture.conversations.runtimeHome).appendingPathComponent("native-direct.jsonl")
        try Data(#"{"type":"user","uuid":"uuid-taken","message":{"role":"user","content":"Hi"}}"#.utf8).write(to: transcript)
        try CoordinatorWorkspaceRecord(
            workspaceID: try #require(fixture.store.state.coordinatorWorkspaceID),
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: transcript.path,
                scopedWorkspaceIDs: nil,
                messagesInTurn: messagesInTurn,
                cutOffMessage: cutOffMessage
            )
        ).save(to: try #require(fixture.workspaceFileURL))
    }

    @MainActor
    @Test func aRestartStartsANewConversationWithoutTheCutOffNotice() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        let recordFile = try #require(fixture.workspaceFileURL)
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        let transcript = URL(filePath: fixture.conversations.runtimeHome).appendingPathComponent("native-direct.jsonl")
        try Data(#"{"type":"user","uuid":"uuid-taken","message":{"role":"user","content":"Hi"}}"#.utf8).write(to: transcript)
        try CoordinatorWorkspaceRecord(
            workspaceID: workspaceID,
            panelID: fixture.panelID,
            directSession: .init(
                nativeSessionID: "native-direct",
                transcriptPath: transcript.path,
                scopedWorkspaceIDs: nil,
                messagesInTurn: [.init(id: "mac-1", messageID: "uuid-taken", text: "Hi", byUser: true)]
            )
        ).save(to: recordFile)
        fixture.relaunch()

        fixture.controller.recoverDirectTurnForTesting(resumes: false)

        #expect(fixture.controller.cutOffMessage == nil)
        #expect(fixture.controller.pausedEntries.isEmpty)
        #expect(CoordinatorWorkspaceRecord.load(from: recordFile)?.directSession?.messagesInTurn == nil)
    }

    /// A Codex coordinator's record names Codex, so the relaunch reads
    /// Codex's conversation file. The message that the file shows had its
    /// turn cut off. The one that it does not show may still be Codex's:
    /// it waits as an interrupted message, and nothing calls it not sent.
    @MainActor
    @Test func aQuitDuringACodexTurnReadsCodexsConversationFile() async throws {
        let fixture = try CoordinatorChatFixture(savesQueue: true, savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        let recordFile = try #require(fixture.workspaceFileURL)
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        let rollout = URL(filePath: fixture.conversations.runtimeHome).appendingPathComponent("rollout-codex.jsonl")
        try Data(#"""
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"01a2","client_id":"mac-1","content":[{"type":"text","text":"Summarize the open pull requests"}]}}}
        """#.utf8).write(to: rollout)
        try CoordinatorWorkspaceRecord(
            workspaceID: workspaceID,
            panelID: fixture.panelID,
            directSession: .init(
                agent: AgentKind.codex.rawValue,
                nativeSessionID: "thread-1",
                transcriptPath: rollout.path,
                scopedWorkspaceIDs: nil,
                messagesInTurn: [
                    .init(id: "mac-1", messageID: "line-1", text: "Summarize the open pull requests", byUser: true),
                    .init(id: "phone-1", messageID: "line-2", text: "And the failing checks", byUser: true),
                ]
            )
        ).save(to: recordFile)
        fixture.relaunch()

        fixture.controller.recoverDirectTurnForTesting(resumes: true)

        #expect(fixture.controller.cutOffMessage?.id == "mac-1")
        #expect(fixture.controller.pausedEntries.map(\.text) == ["And the failing checks"])
        #expect(fixture.controller.pausedEntries.allSatisfy { $0.typingWasInterrupted && $0.quitBeforeTaken == false })
        let saved = try #require(CoordinatorWorkspaceRecord.load(from: recordFile)?.directSession)
        #expect(saved.agentKind == .codex)
        #expect(saved.messagesInTurn == nil)
        #expect(saved.cutOffMessage?.id == "mac-1")

        // The chat's notice names the agent of the record's conversation,
        // not the coordinator's agent setting, which says Claude here.
        let conversations = fixture.conversations
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        conversations.service.attachDirectSession(session)
        fixture.chat.show(panelID: fixture.panelID)
        let cutOffNotice = CoordinatorChatModel.Notice.turnCutOff(message: "Summarize the open pull requests", agent: .codex)
        try await fixture.waitUntil("the cut-off turn's notice") { fixture.chat.notice == cutOffNotice }
        if #available(macOS 15.0, *) {
            #expect(CoordinatorChatView.text(for: cutOffNotice).contains("Toastty or Codex quit during it"))
        }
    }

    // MARK: - While Toastty runs

    /// Claude Code ends by itself during a turn, and Toastty keeps running.
    /// The chat keeps the conversation's rows until the next start, and a
    /// request that waited keeps its card with no form. Its notice offers
    /// Resume when Toastty has the conversation to go on with: a direct
    /// session's saved record, or the conversation that the coordinator's
    /// terminal saved while its agent ran.
    @MainActor
    @Test(arguments: [(true, true), (true, false), (false, true)])
    func theChatKeepsItsRowsWhenTheAgentEndsByItself(direct: Bool, savedConversation: Bool) async throws {
        let fixture = try CoordinatorChatFixture(
            savesWorkspaceRecord: true, agent: .claude, initialUserMessages: ["Check the open pull requests"]
        )
        defer { fixture.tearDown() }
        if direct, savedConversation {
            // What the direct session saved when it started.
            try CoordinatorWorkspaceRecord(
                workspaceID: try #require(fixture.store.state.coordinatorWorkspaceID),
                panelID: fixture.panelID,
                directSession: .init(
                    nativeSessionID: "native-direct",
                    transcriptPath: fixture.conversations.resumeRecord.sessionFilePath,
                    scopedWorkspaceIDs: nil
                )
            ).save(to: try #require(fixture.workspaceFileURL))
            fixture.relaunch()
        }
        fixture.chat.show(panelID: fixture.panelID)
        try await fixture.waitUntil("the conversation's rows") { fixture.chat.presentation.rows.isEmpty == false }
        let conversations = fixture.conversations
        if direct == false {
            // A message in Claude's transcript, so the conversation is not
            // an empty one that shows the introduction.
            try conversations.appendToTranscript(Data((#"{"type":"user","uuid":"u-1","timestamp":"2026-08-07T10:00:30.000Z","message":{"role":"user","content":"Summarize the open pull requests"}}"# + "\n").utf8))
            try await fixture.waitUntil("the message's row") { fixture.chat.presentation.rows.contains { row in
                if case .sessionBindingChanged = row.content { return false }
                return true
            } }
        }
        let session = DirectSessionStandIn(
            panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service
        )
        if direct {
            conversations.service.attachDirectSession(session)
            conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
            session.agentWrites(#"{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}"#)
            session.agentWrites(#"{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"toolu_1","input":{"command":"git push"}}}"#)
            try await fixture.waitUntil("the request's form") { fixture.chat.interactionAnswerStates.count == 1 }
            try await fixture.waitUntil("the request's card") { Self.hasPermissionCard(fixture.chat) }
        }
        let rows = fixture.chat.presentation.rows
        // A direct session's terminal is a plain shell, which saved no
        // conversation to resume, so the conversation leaves the list when
        // its agent ends. A terminal drops its saved conversation when the
        // agent's command finishes, which can come before the session's
        // stop: the controller read it while the agent ran.
        #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))

        // What the end of the process does.
        if direct {
            fixture.controller.noteDirectSessionEndedForTesting(reason: "Claude Code ended (status 9).")
            conversations.service.detachDirectSession(session)
        }
        conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())

        try await fixture.waitUntil("the agent's end") { fixture.controller.status?.agentState == .notRunning }
        // The chat read that the conversation is gone.
        try await fixture.waitUntil("the chat without the conversation") { fixture.chat.summary == nil }
        let reason = direct ? "Claude Code ended (status 9)." : "Claude Code ended."
        #expect(fixture.chat.notice == (savedConversation ? .agentEnded(reason: reason) : .agentNotRunning(reason: reason)))
        #expect(fixture.controller.canResumeEndedAgent == savedConversation)
        #expect(fixture.chat.presentation.rows == rows)
        #expect(fixture.chat.showsIntroduction == false)
        // Nothing can answer the request now: its card has no form.
        #expect(fixture.chat.interactionAnswerStates.isEmpty)
        #expect(fixture.controller.endedAgentName == "Claude Code")
    }

    /// The end of a Codex direct session names Codex, and Resume goes on
    /// with Codex's saved conversation, not with a Claude one.
    @MainActor
    @Test func theEndOfACodexDirectSessionNamesCodex() async throws {
        let fixture = try CoordinatorChatFixture(savesWorkspaceRecord: true, agent: .claude)
        defer { fixture.tearDown() }
        try CoordinatorWorkspaceRecord(
            workspaceID: try #require(fixture.store.state.coordinatorWorkspaceID),
            panelID: fixture.panelID,
            directSession: .init(
                agent: AgentKind.codex.rawValue,
                nativeSessionID: "thread-1",
                transcriptPath: fixture.conversations.resumeRecord.sessionFilePath,
                scopedWorkspaceIDs: nil
            )
        ).save(to: try #require(fixture.workspaceFileURL))
        fixture.relaunch()
        let conversations = fixture.conversations
        conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
        #expect(conversations.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: nil)))

        fixture.controller.noteDirectSessionEndedForTesting(reason: "Codex ended (status 9).", agent: .codex)
        conversations.sessionRuntimeStore.stopSession(sessionID: conversations.sessionID, at: Date())

        try await fixture.waitUntil("the agent's end") { fixture.controller.status?.agentState == .notRunning }
        #expect(fixture.controller.endedAgentName == "Codex")
        #expect(fixture.controller.canResumeEndedAgent)
        // A Claude conversation is not the one to go on with.
        fixture.controller.noteDirectSessionEndedForTesting(reason: "Claude Code ended (status 9).", agent: .claude)
        #expect(fixture.controller.endedAgentName == "Claude Code")
        #expect(fixture.controller.canResumeEndedAgent == false)
    }

    @MainActor
    private static func hasPermissionCard(_ chat: CoordinatorChatModel) -> Bool {
        chat.presentation.rows.contains { row in
            guard case .interaction(let card) = row.content else { return false }
            return card.interaction.kind == .permission
        }
    }

    @MainActor
    private static func warnings(_ chat: CoordinatorChatModel) -> [String] {
        chat.presentation.sendItems.compactMap { item in
            guard case .queued(let queued) = item.content else { return nil }
            return queued.warning
        }
    }

    @MainActor
    @Test func theNoticeQuotesTheMessageWithoutToasttysFirstLine() {
        let fromSender = "[Toastty] From a terminal command: Toastty cannot tell who ran it. Message ID 0AC62612-B148-49A9-88AE-A5EE72F1E3FF.\nRun the slow check"
        #expect(CoordinatorChatModel.excerpt(of: fromSender) == "Run the slow check")
        #expect(CoordinatorChatModel.excerpt(of: "First line\nSecond line") == "First line…")
        #expect(CoordinatorChatModel.excerpt(of: String(repeating: "a", count: 100)) == String(repeating: "a", count: 80) + "…")
    }

    // MARK: - Claude's transcript

    @Test func onlyAWholeUserRecordCountsAsTaken() {
        let transcript = Data(#"""
        {"type":"user","uuid":"taken","message":{"role":"user","content":"Hi"}}
        {"type":"assistant","uuid":"assistant-id","parentUuid":"parent-only","message":{"role":"assistant","content":[]}}
        {"type":"user","uuid":"cut-short","message":{"ro
        """#.utf8)
        let taken = DirectTurnRecovery.takenMessageIDs(
            in: transcript, among: ["taken", "assistant-id", "parent-only", "cut-short", "absent"]
        )
        #expect(taken == ["taken"])
    }

    @Test func aTranscriptThatCannotBeReadDecidesNothing() {
        let message = CoordinatorWorkspaceRecord.UnfinishedMessage(id: "m", messageID: "u", text: "Hi", byUser: true)
        for agent in [AgentKind.claude, .codex] {
            let outcome = DirectTurnRecovery.resolve([message], transcriptPath: "/nonexistent/transcript.jsonl", agent: agent)
            #expect(outcome == DirectTurnRecovery.Outcome(unknown: [message]))
        }
    }

    // MARK: - Codex's conversation file

    /// Codex records a message that it took with the sender's ID as its
    /// client ID. A message that the file does not show may still be
    /// Codex's, so nothing says that it was not sent.
    @Test func codexsFileIsReadForTheSendersID() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        // The first two lines are as Codex 0.167.0 wrote them. A kill cut
        // the last line short.
        try Data(#"""
        {"timestamp":"2026-11-29T01:28:10.000Z","type":"event_msg","payload":{"type":"item_completed","thread_id":"t","turn_id":"u","item":{"type":"UserMessage","id":"01a226a2-1c22-7801-ad0f-bd0643caa29c","client_id":"mac-1","content":[{"type":"text","text":"Summarize the open pull requests","text_elements":[]}]}}}
        {"timestamp":"2026-11-29T01:28:11.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"mac-absent is the ID that the user named"}]}}
        {"timestamp":"2026-11-29T01:28:12.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","client_id":"mac-cut
        """#.utf8).write(to: file)
        let messages = ["mac-1", "mac-absent", "mac-cut"].map {
            CoordinatorWorkspaceRecord.UnfinishedMessage(id: $0, messageID: "line-\($0)", text: $0, byUser: true)
        }
        let outcome = DirectTurnRecovery.resolve(messages, transcriptPath: file.path, agent: .codex)
        #expect(outcome == DirectTurnRecovery.Outcome(taken: [messages[0]], unknown: [messages[1], messages[2]]))
        // Claude's rule does not read Codex's records: with Claude's file,
        // a message that is not there was not taken.
        #expect(DirectTurnRecovery.resolve(messages, transcriptPath: file.path, agent: .claude).notTaken == messages)
    }

    // MARK: - The session's list

    /// A stand-in for Claude Code: it answers the start request, takes each
    /// message (writes it back under its `uuid`) except one that says HOLD,
    /// and ends the turn at a message that says END, without taking it.
    private static let standInScript = #"""
    IFS= read -r start
    id=$(printf '%s' "$start" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"account":{"subscriptionType":"Claude Max"}}}}\n' "$id"
    while IFS= read -r line; do
      uuid=$(printf '%s' "$line" | sed -n 's/.*"uuid":"\([^"]*\)".*/\1/p')
      case "$line" in
        *HOLD*) ;;
        *END*) printf '{"type":"result","subtype":"success","is_error":false}\n' ;;
        *) printf '{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}\n{"type":"user","uuid":"%s","isReplay":true,"message":{"role":"user","content":"taken"}}\n' "$uuid" ;;
      esac
    done
    """#

    @MainActor
    @Test func aMessageLeavesTheSessionsListAtTheEndOfTheTurnThatTookIt() async throws {
        let reports = Reports()
        let session = AgentDirectSession(
            panelID: UUID(),
            sessionID: "direct",
            agent: .claude,
            driver: ClaudeStreamSession(requirements: .init(requiresPlanSignIn: true), at: Date()),
            host: nil,
            onTurnEnd: { _ in },
            onMessagesInTurnChange: { reports.all.append($0) },
            onEnd: { _ in }
        )
        try session.start(launch: AgentProcessLaunch(
            executablePath: "/bin/sh",
            arguments: ["-c", Self.standInScript],
            environment: ["PATH": "/usr/bin:/bin"],
            directory: NSTemporaryDirectory()
        ))
        defer { session.stop() }
        try await Self.waitUntil("the start") { session.phase == .ready }
        session.admit()

        #expect(session.send(text: "Check the build", clientRequestID: "m1", deliveryMode: .prompt) == .delivered)
        // The owner heard of it before the process could take it.
        #expect(reports.all.first?.map(\.clientRequestID) == ["m1"])
        #expect(reports.all.first?.first?.isTaken == false)
        try await Self.waitUntil("the receipt") { session.messagesInTurn.first?.isTaken == true }

        #expect(session.send(text: "HOLD: only this week", clientRequestID: "m2", deliveryMode: .steer) == .delivered)
        #expect(session.send(text: "END", clientRequestID: "m3", deliveryMode: .prompt) == .delivered)
        // The turn ended: the message it took leaves. Claude holds the
        // other two for the next turn, so they stay.
        try await Self.waitUntil("the turn's end") { session.messagesInTurn.map(\.clientRequestID) == ["m2", "m3"] }
        #expect(session.messagesInTurn.allSatisfy { $0.isTaken == false })
        #expect(reports.all.last == session.messagesInTurn)
    }

    @MainActor
    private final class Reports {
        var all: [[AgentDirectSession.MessageInTurn]] = []
    }

    @MainActor
    private static func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while condition() == false {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
