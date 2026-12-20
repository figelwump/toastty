import Foundation
import RemoteProtocol
import Testing
@testable import CoreState

/// Drives `ClaudeStreamSession` with the lines that Claude Code 2.1.332
/// wrote in stream-json mode, shortened to the fields that the session
/// reads. A projector with `hostReadsTurnState` takes the observations, as
/// in the app.
struct ClaudeStreamSessionTests {
    // MARK: - The start

    @Test func aStartWithoutAPlanSignInFailsBeforeAnyMessage() {
        // Claude Code in bare mode reads no sign-in: its account has no plan.
        var session = ClaudeStreamSession(at: Self.start)
        _ = session.startRequestLine()
        let outputs = session.receive(
            line: Self.startAnswer(session, account: #"{"tokenSource":"none","apiProvider":"firstParty"}"#),
            at: Self.start
        )
        guard case .failed(let reason)? = outputs.first else {
            Issue.record("Expected the start to fail, got \(outputs)")
            return
        }
        #expect(reason.contains("without a Claude plan sign-in"))
        // The host can offer the sign-in for this failure.
        #expect(session.stoppingFailure == .signedOut)
        let refused = session.messageLine(text: "hello", clientRequestID: "m1")
        #expect(refused == nil)
        let ignored = session.receive(line: Self.systemInit(), at: Self.start)
        #expect(ignored.isEmpty)
    }

    @Test func aStartWithoutTheRequiredSkillFails() {
        var session = ClaudeStreamSession(
            requirements: .init(anyOfCommands: ["toastty:toastty-coordinator", "toastty-coordinator"]),
            at: Self.start
        )
        _ = session.startRequestLine()
        let outputs = session.receive(line: Self.startAnswer(session, commands: ["deep-research"]), at: Self.start)
        guard case .failed(let reason)? = outputs.first else {
            Issue.record("Expected the start to fail, got \(outputs)")
            return
        }
        #expect(reason.contains("without Toastty's skills"))
        // A sign-in does not fix this failure.
        #expect(session.stoppingFailure == nil)

        var withSkill = ClaudeStreamSession(
            requirements: .init(anyOfCommands: ["toastty:toastty-coordinator", "toastty-coordinator"]),
            at: Self.start
        )
        _ = withSkill.startRequestLine()
        let started = withSkill.receive(
            line: Self.startAnswer(withSkill, commands: ["deep-research", "toastty:toastty-coordinator"]),
            at: Self.start
        )
        #expect(started.first == .ready(details: Self.account.details))
    }

    @Test func aTurnThatWouldBillAnAPIKeyStopsTheSession() {
        var session = Self.readySession()
        let outputs = session.receive(line: Self.systemInit(apiKeySource: "ANTHROPIC_API_KEY"), at: Self.start)
        guard case .failed(let reason)? = outputs.first else {
            Issue.record("Expected the session to fail, got \(outputs)")
            return
        }
        #expect(reason.contains("ANTHROPIC_API_KEY"))
        #expect(session.phase == .failed(reason))
    }

    @Test func aTurnRefusedForALostSignInStopsTheSessionAndOffersTheSignIn() throws {
        // The user signed out in another Claude Code. Claude Code 2.1.332
        // then answers the next message itself, with this record.
        var session = Self.readySession()
        let sent = try Self.send("What needs me?", id: "m1", to: &session)
        let messageID = try Self.messageID(of: sent)
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.user("What needs me?", uuid: messageID, replay: true), at: Self.start)
        #expect(session.stoppingFailure == nil)

        let refused = #"{"type":"assistant","message":{"id":"58ac80a7","model":"<synthetic>","role":"assistant","stop_reason":"stop_sequence","stop_sequence":"","type":"message","content":[{"type":"text","text":"Not logged in · Please run /login"}]},"parent_tool_use_id":null,"session_id":"native-1","uuid":"254a239c","timestamp":"\#(Self.stamp)","error":"authentication_failed","is_api_error_message":true,"user_message_uuids":["\#(messageID)"]}"#
        #expect(Self.turnEnds(session.receive(line: refused, at: Self.start)).isEmpty)
        #expect(session.isTurnRunning)
        let result = Self.failedResult(answering: messageID)
        let outputs = session.receive(line: result, at: Self.start)
        guard case .failed(let reason)? = outputs.last else {
            Issue.record("Expected the session to fail, got \(outputs)")
            return
        }
        #expect(reason.contains("lost its Claude plan sign-in"))
        // The turn ended as a failed turn of that message first, so its
        // sender, such as a wake digest, can send it again.
        #expect(outputs.contains(.turnEnded(.init(
            clientRequestIDs: ["m1"], failed: true, interrupted: false,
            errorMessage: ClaudeStreamFailure.signedOut.message, claudeFailure: .signedOut
        ))))
        #expect(session.phase == .failed(reason))
        #expect(session.stoppingFailure == .signedOut)
        #expect(session.receive(line: result, at: Self.start).isEmpty)
        // No further message goes to a process without a sign-in.
        #expect(session.messageLine(text: "again", clientRequestID: "m2") == nil)
    }

    @Test func anAnswerWithAnotherErrorDoesNotStopTheSession() throws {
        // A rate limit or a server error ends the turn, not the session.
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        let overloaded = #"{"type":"assistant","message":{"id":"m-err","model":"<synthetic>","role":"assistant","stop_reason":"stop_sequence","type":"message","content":[{"type":"text","text":"API Error: Overloaded"}]},"parent_tool_use_id":null,"session_id":"native-1","uuid":"u-err","timestamp":"\#(Self.stamp)","error":"server_error","is_api_error_message":true}"#
        let outputs = session.receive(line: overloaded, at: Self.start)
        #expect(outputs.contains { if case .failed = $0 { return true } else { return false } } == false)
        #expect(session.phase == .ready)
        #expect(session.stoppingFailure == nil)
        let ended = Self.turnEnds(session.receive(line: Self.failedResult(status: 529), at: Self.start))
        #expect(ended.map(\.claudeFailure) == [.transient(httpStatus: 529)])
        #expect(session.phase == .ready)
    }

    @Test(arguments: [true, false])
    func accessDenialStopsWithoutOfferingSignIn(hasTerminalStatus: Bool) throws {
        var session = Self.readySession()
        let sent = try Self.send("Check the tasks", id: "wake", to: &session)
        let id = try Self.messageID(of: sent)
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        let retry = #"{"type":"system","subtype":"api_retry","session_id":"native-1","error_status":403,"error":"authentication_failed","attempt":1}"#
        if !hasTerminalStatus {
            #expect(session.receive(line: retry, at: Self.start).isEmpty)
            #expect(session.isTurnRunning)
        }
        let refused = Self.providerError(
            "authentication_failed", "Failed to authenticate. API Error: 403 Access denied",
            answering: id, status: hasTerminalStatus ? 403 : nil
        )
        #expect(Self.turnEnds(session.receive(line: refused, at: Self.start)).isEmpty)
        let result = Self.failedResult(answering: id, status: hasTerminalStatus ? 403 : nil)
        let outputs = session.receive(line: result, at: Self.start)
        let failure = ClaudeStreamFailure.accessDenied(httpStatus: 403)
        #expect(Self.turnEnds(outputs).map(\.claudeFailure) == [failure])
        #expect(Self.turnEnds(outputs).first?.clientRequestIDs == ["wake"])
        #expect(outputs.last == .failed(failure.message))
        #expect(session.stoppingFailure == failure)
    }

    @Test func onlyAnExplicitCredentialFailureOffersSignIn() {
        var session = Self.readySession()
        let ambiguous = Self.providerError("authentication_failed", "Failed to authenticate", answering: "untracked")
        _ = session.receive(line: ambiguous, at: Self.start)
        let unknown = session.receive(line: Self.failedResult(), at: Self.start)
        #expect(Self.turnEnds(unknown).map(\.claudeFailure) == [.unknown])
        #expect(session.phase == .ready)
        #expect(session.stoppingFailure == nil)

        let unauthorized = session.receive(line: Self.failedResult(status: 401), at: Self.start)
        #expect(Self.turnEnds(unauthorized).map(\.claudeFailure) == [.accessDenied(httpStatus: 401)])
        #expect(session.stoppingFailure == .accessDenied(httpStatus: 401))
    }

    @Test func quotaNeedsSpecificEvidenceAndKeepsOnlyTheCurrentTurnsReset() throws {
        var session = Self.readySession()
        let sent = try Self.send("Check the tasks", id: "quota", to: &session)
        let id = try Self.messageID(of: sent)
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        let reset = Self.start.addingTimeInterval(3_600)
        let rejection = #"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":\#(reset.timeIntervalSince1970)}}"#
        #expect(session.receive(line: rejection, at: Self.start).isEmpty)
        let assistant = Self.providerError("rate_limit", "You've hit your session limit", answering: id)
        _ = session.receive(line: assistant, at: Self.start)
        let outputs = session.receive(line: Self.failedResult(answering: id, status: 429), at: Self.start)
        #expect(Self.turnEnds(outputs).first?.claudeFailure == .quotaExhausted(resetsAt: reset))
        #expect(session.phase == .ready)

        let next = try Self.send("Check again", id: "next", to: &session)
        let nextID = try Self.messageID(of: next)
        let throttle = Self.providerError("rate_limit", "API Error: Request rejected (429)", answering: nextID)
        _ = session.receive(line: throttle, at: Self.start)
        let ended = Self.turnEnds(session.receive(line: Self.failedResult(answering: nextID, status: 429), at: Self.start))
        #expect(ended.map(\.claudeFailure) == [.unknown])
        #expect(session.phase == .ready)
    }

    @Test func mismatchedAndDuplicateFailuresCannotSettleAnotherSend() throws {
        var session = Self.readySession()
        let first = try Self.messageID(of: Self.send("First", id: "first", to: &session))
        let second = try Self.messageID(of: Self.send("Second", id: "second", to: &session))
        let unrelated = Self.providerError(
            "authentication_failed", "Not logged in · Please run /login", answering: second, uuid: "other"
        )
        let subagent = Self.providerError(
            "authentication_failed", "Not logged in · Please run /login", answering: first, uuid: "child",
            parentToolUseID: "tool-use"
        )
        let current = Self.providerError("server_error", "Temporary", answering: first, status: 529, uuid: "current")
        for frame in [current, unrelated, subagent, current] {
            #expect(Self.turnEnds(session.receive(line: frame, at: Self.start)).isEmpty)
        }
        let result = Self.failedResult(answering: first)
        let ended = Self.turnEnds(session.receive(line: result, at: Self.start))
        #expect(ended.map(\.claudeFailure) == [.transient(httpStatus: 529)])
        #expect(ended.first?.clientRequestIDs == ["first"])
        #expect(session.receive(line: result, at: Self.start).isEmpty)
        _ = session.receive(line: current, at: Self.start)
        #expect(!session.isTurnRunning)
        let next = Self.turnEnds(session.receive(line: Self.failedResult(answering: second), at: Self.start))
        #expect(next.map(\.claudeFailure) == [.unknown])
        #expect(next.first?.clientRequestIDs == ["second"])
        #expect(session.phase == .ready)
    }

    @Test func aTypedQuotaResultUsesTheProviderResetWhenPresent() {
        let reset = Self.start.addingTimeInterval(3_600)
        for seconds in [reset.timeIntervalSince1970, nil] {
            var session = Self.readySession()
            let result = ClaudeStreamSession.jsonLine([
                "type": "result", "subtype": "success", "is_error": true,
                "terminal_reason": "api_error", "api_error_status": 429, "api_error": "usage_limit_reached",
                "api_error_params": ["rate_limit_info": ["resetsAt": seconds.map { $0 as Any } ?? NSNull()]],
            ])
            let ended = Self.turnEnds(session.receive(line: result, at: Self.start))
            #expect(ended.map(\.claudeFailure) == [.quotaExhausted(resetsAt: seconds == nil ? nil : reset)])
        }
    }

    // MARK: - Messages and turns

    @Test func aMessageIsConfirmedByItsOwnReceiptAndTheTurnEndOpensThePromptAtOnce() throws {
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        guard case .openPrompt(let firstEpoch) = projector.inputAvailability else {
            Issue.record("Expected an open prompt after the start")
            return
        }

        let line = try Self.send("Reply with ONE", id: "msg-1", to: &session)
        let messageID = try Self.messageID(of: line)
        var outputs: [ClaudeStreamSession.Output] = []
        outputs += session.receive(line: Self.systemInit(), at: Self.start)
        #expect(session.isTurnRunning)
        // Another message with the same text is not the receipt.
        outputs += session.receive(line: Self.user("Reply with ONE", uuid: "someone-else", replay: true), at: Self.start)
        outputs += session.receive(line: Self.user("Reply with ONE", uuid: messageID, replay: true), at: Self.start)
        outputs += session.receive(line: Self.assistantText("ONE", uuid: "a1", messageID: "api-1"), at: Self.start)
        outputs += session.receive(
            line: Self.result(answering: [messageID]),
            at: Self.start
        )
        Self.ingest(outputs, into: &projector)

        let users = projector.events.compactMap { event -> ConversationUserMessagePayload? in
            guard case .userMessage(let payload) = event.payload else { return nil }
            return payload
        }
        #expect(users.map(\.clientRequestID) == [nil, "msg-1"])
        #expect(users.last?.origin == .remote)
        #expect(session.isTurnRunning == false)
        // No stabilization window: the prompt is open with the turn's end.
        guard case .openPrompt(let nextEpoch) = projector.inputAvailability else {
            Issue.record("Expected an open prompt after the turn, got \(projector.inputAvailability)")
            return
        }
        #expect(nextEpoch != firstEpoch)
        #expect(projector.pendingPromptStabilizationToken == nil)
        #expect(outputs.contains(.turnEnded(.init(
            clientRequestIDs: ["msg-1"], failed: false, interrupted: false, queuedTurnCount: 0
        ))))
    }

    @Test func assistantTextMatchesTheTranscriptFilesRecord() throws {
        // The stream gives the text before its stop reason. The file's
        // record has it. Both have one fingerprint, so they must agree on
        // whether the text is the turn's final answer.
        var session = Self.readySession()
        var outputs: [ClaudeStreamSession.Output] = []
        outputs += session.receive(line: Self.systemInit(), at: Self.start)
        outputs += session.receive(line: Self.assistantText("I will run it.", uuid: "a1", messageID: "api-1"), at: Self.start)
        outputs += session.receive(line: Self.assistantToolUse(callID: "toolu_1", uuid: "a2", messageID: "api-1"), at: Self.start)
        outputs += session.receive(line: Self.toolResult(callID: "toolu_1", uuid: "u2"), at: Self.start)
        outputs += session.receive(line: Self.assistantText("Done.", uuid: "a3", messageID: "api-2"), at: Self.start)
        // Held until the turn's end says what it is.
        #expect(Self.transcript(outputs).contains { $0.fingerprint == "assistant:a3:0" } == false)
        outputs += session.receive(line: Self.result(answering: []), at: Self.start)

        let file = ClaudeTranscriptParser.parseContents("""
        {"type":"assistant","uuid":"a1","timestamp":"\(Self.stamp)","message":{"id":"api-1","model":"claude-haiku","stop_reason":"tool_use","content":[{"type":"text","text":"I will run it."}]}}
        {"type":"assistant","uuid":"a2","timestamp":"\(Self.stamp)","message":{"id":"api-1","model":"claude-haiku","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls"}}]}}
        {"type":"user","uuid":"u2","timestamp":"\(Self.stamp)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"ok"}]}}
        {"type":"assistant","uuid":"a3","timestamp":"\(Self.stamp)","message":{"id":"api-2","model":"claude-haiku","stop_reason":"end_turn","content":[{"type":"text","text":"Done."}]}}
        """).observations
        let fromFile = Dictionary(uniqueKeysWithValues: file.map { ($0.fingerprint, $0.payload) })
        let fromStream = Self.transcript(outputs)
        #expect(fromStream.map(\.fingerprint) == ["assistant:a1:0", "call:toolu_1", "call_out:toolu_1", "assistant:a3:0"])
        for observation in fromStream {
            #expect(fromFile[observation.fingerprint] == observation.payload, "\(observation.fingerprint)")
            // Content has no say over the prompt: the file may give it first.
            #expect(observation.mayAuthorizeCurrentRuntime == false)
        }
    }

    @Test func anInterruptRequestIsNotAStop() throws {
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        let noTurnToStop = session.interruptLine()
        #expect(noTurnToStop == nil)

        let line = try Self.send("Work", id: "msg-1", to: &session)
        Self.ingest(session.receive(line: Self.systemInit(), at: Self.start), into: &projector)
        let interruptLine = session.interruptLine()
        let interrupt = try #require(interruptLine)
        #expect(interrupt.contains(#""subtype":"interrupt""#))
        // The turn runs until Claude reports its end.
        #expect(session.isTurnRunning)
        #expect(session.interruptRequested)
        #expect(projector.state == .working)

        // Claude writes its interrupt marker as a user record. The turn's
        // end is the result, once.
        var outputs = session.receive(line: Self.user("[Request interrupted by user]", uuid: "marker"), at: Self.start)
        outputs += session.receive(
            line: Self.result(subtype: "error_during_execution", answering: [try Self.messageID(of: line)]),
            at: Self.start
        )
        Self.ingest(outputs, into: &projector)
        #expect(outputs.contains(.turnEnded(.init(
            clientRequestIDs: ["msg-1"], failed: false, interrupted: true, queuedTurnCount: 0
        ))))
        let states = projector.events.compactMap { event -> RemoteSessionState? in
            guard case .statusChanged(let payload) = event.payload else { return nil }
            return payload.state
        }
        #expect(states.suffix(2) == [.interrupted, .awaitingInput])
        guard case .openPrompt = projector.inputAvailability else {
            Issue.record("Expected an open prompt after the stopped turn")
            return
        }
    }

    @Test func compactionWhileIdleStartsNoWorkAndTheNextMessageStartsOneTurn() throws {
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        let first = try Self.send("Earlier work", id: "msg-1", to: &session)
        var outputs = session.receive(line: Self.systemInit(), at: Self.start)
        outputs += session.receive(line: Self.user("Earlier work", uuid: try Self.messageID(of: first), replay: true), at: Self.start)
        outputs += session.receive(line: Self.result(answering: [try Self.messageID(of: first)]), at: Self.start)
        Self.ingest(outputs, into: &projector)

        // Claude compacts. Its summary is a user record that names the
        // earlier work. It is context, not a message.
        outputs = session.receive(line: #"{"type":"system","subtype":"status","status":"compacting"}"#, at: Self.start)
        #expect(session.isCompacting)
        outputs += session.receive(line: #"{"type":"system","subtype":"status","status":null}"#, at: Self.start)
        outputs += session.receive(line: #"{"type":"system","subtype":"compact_boundary","uuid":"boundary"}"#, at: Self.start)
        outputs += session.receive(
            line: Self.user("This session is being continued. Earlier work", uuid: "summary", synthetic: true),
            at: Self.start
        )
        outputs += session.receive(line: Self.result(answering: []), at: Self.start)
        Self.ingest(outputs, into: &projector)
        #expect(session.isTurnRunning == false)
        #expect(session.isCompacting == false)
        guard case .openPrompt = projector.inputAvailability else {
            Issue.record("Expected an open prompt after compaction")
            return
        }
        let turnsBefore = Self.turnEndCount(in: projector)

        let next = try Self.send("New work", id: "msg-2", to: &session)
        outputs = session.receive(line: Self.systemInit(), at: Self.start)
        outputs += session.receive(line: Self.user("New work", uuid: try Self.messageID(of: next), replay: true), at: Self.start)
        outputs += session.receive(line: Self.result(answering: [try Self.messageID(of: next)]), at: Self.start)
        Self.ingest(outputs, into: &projector)
        #expect(Self.turnEndCount(in: projector) == turnsBefore + 1)
        let texts = projector.events.compactMap { event -> String? in
            guard case .userMessage(let payload) = event.payload else { return nil }
            return payload.text
        }
        #expect(texts == ["Earlier work", "New work"])
    }

    @Test func aResultWithNoSignOfATurnStillOpensThePromptAgain() throws {
        // `/context` is answered by Claude Code itself. The message used
        // the prompt, so the result must open a new one.
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        guard case .openPrompt(let before) = projector.inputAvailability else {
            Issue.record("Expected an open prompt")
            return
        }
        Self.ingest(session.receive(line: Self.result(answering: []), at: Self.start), into: &projector)
        guard case .openPrompt(let after) = projector.inputAvailability else {
            Issue.record("Expected an open prompt")
            return
        }
        #expect(after != before)
    }

    @Test func recordsFromBeforeTheStartAndFromSubagentsStartNoTurn() {
        var session = Self.readySession()
        // A resumed process can write earlier records again.
        var outputs = session.receive(
            line: Self.user("Old message", uuid: "old", timestamp: "2026-11-01T00:00:00.000Z"),
            at: Self.start
        )
        #expect(session.isTurnRunning == false)
        #expect(Self.transcript(outputs).map(\.fingerprint) == ["user:old"])
        // A background subagent writes while no root turn runs.
        outputs = session.receive(
            line: #"{"type":"assistant","uuid":"sub","parent_tool_use_id":"toolu_agent","timestamp":"\#(Self.stamp)","message":{"id":"api-s","content":[{"type":"text","text":"subagent"}]}}"#,
            at: Self.start
        )
        #expect(session.isTurnRunning == false)
        #expect(outputs.isEmpty)
    }

    // MARK: - Requests

    @Test func aPermissionRequestTakesTheFirstAnswerOnly() throws {
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        Self.ingest(session.receive(line: Self.systemInit(), at: Self.start), into: &projector)
        Self.ingest(session.receive(line: Self.permissionRequest(requestID: "req-1", callID: "toolu_1"), at: Self.start), into: &projector)

        let interaction = try #require(projector.pendingInteractions.first)
        #expect(interaction.kind == .permission)
        #expect(interaction.responseID == "req-1")
        #expect(interaction.permission?.toolName == "Bash")
        // An argument that the formatted preview does not show is listed
        // above it, so nobody approves a command they cannot read in full.
        #expect(interaction.permission?.preview.hasSuffix("git push origin main") == true)
        #expect(interaction.permission?.preview.contains("timeout") == true)
        #expect(interaction.questions?.first?.options.map(\.label) == [
            "Allow once", "Always allow Bash(git push origin main)", "Deny",
        ])
        #expect(projector.state == .awaitingInput)

        // The phone allows; the Mac's deny comes second.
        let allow = [RemoteInteractionAnswer(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["allow"])]
        let deny = [RemoteInteractionAnswer(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["deny"])]
        guard case .submitted(let line, let observations) = session.answer(responseID: "req-1", answers: allow, at: Self.start) else {
            Issue.record("Expected the first answer to be submitted")
            return
        }
        let second = session.answer(responseID: "req-1", answers: deny, at: Self.start)
        #expect(second == .notPending)
        let response = try Self.object(line)
        let body = try #require((response["response"] as? [String: Any])?["response"] as? [String: Any])
        #expect((response["response"] as? [String: Any])?["request_id"] as? String == "req-1")
        #expect(body["behavior"] as? String == "allow")
        // The tool input goes back as Claude sent it.
        #expect((body["updatedInput"] as? [String: Any])?["command"] as? String == "git push origin main")
        #expect((body["updatedInput"] as? [String: Any])?["timeout"] as? Int == 120_000)

        // The resolution names the decision that Claude got, and nobody:
        // the session does not know who sent it. The host adds that.
        #expect(Self.resolutions(in: observations) == [ConversationInteractionResolvedPayload(
            interactionID: interaction.id, resolution: .resolved, answers: allow
        )])
        let phone = RemoteInteractionAnswerer.device(id: UUID(), name: "Phone")
        #expect(Self.resolutions(in: observations.map { $0.answered(by: phone) }).map(\.answeredBy) == [phone])

        Self.ingest(observations, into: &projector)
        #expect(projector.pendingInteractions.isEmpty)
        #expect(projector.state == .working)
    }

    @Test func denyStopsTheTurnAndAlwaysAllowCarriesClaudesOwnRule() throws {
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.permissionRequest(requestID: "req-1", callID: "toolu_1"), at: Self.start)
        let deny = [RemoteInteractionAnswer(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["deny"])]
        guard case .submitted(let denyLine, let denyObservations) = session.answer(responseID: "req-1", answers: deny, at: Self.start) else {
            Issue.record("Expected the deny to be submitted")
            return
        }
        #expect(Self.resolutions(in: denyObservations).map(\.answers) == [deny])
        let denied = try #require((try Self.object(denyLine)["response"] as? [String: Any])?["response"] as? [String: Any])
        #expect(denied["behavior"] as? String == "deny")
        #expect(denied["interrupt"] as? Bool == true)
        #expect(denied["updatedInput"] == nil)

        _ = session.receive(line: Self.permissionRequest(requestID: "req-2", callID: "toolu_2"), at: Self.start)
        let always = [RemoteInteractionAnswer(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["always:0"])]
        guard case .submitted(let alwaysLine, let alwaysObservations) = session.answer(responseID: "req-2", answers: always, at: Self.start) else {
            Issue.record("Expected the always-allow to be submitted")
            return
        }
        #expect(Self.resolutions(in: alwaysObservations).map(\.answers) == [always])
        let allowed = try #require((try Self.object(alwaysLine)["response"] as? [String: Any])?["response"] as? [String: Any])
        let rule = try #require((allowed["updatedPermissions"] as? [[String: Any]])?.first)
        #expect(rule["destination"] as? String == "localSettings")

        // An answer that names no offered option changes nothing.
        _ = session.receive(line: Self.permissionRequest(requestID: "req-3", callID: "toolu_3"), at: Self.start)
        let unknown = [RemoteInteractionAnswer(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["always:7"])]
        let invalid = session.answer(responseID: "req-3", answers: unknown, at: Self.start)
        #expect(invalid == .invalid)
        #expect(session.pendingResponseIDs == ["req-3"])
    }

    @Test func aQuestionIsAnsweredWithTheChosenLabels() throws {
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        Self.ingest(session.receive(line: Self.systemInit(), at: Self.start), into: &projector)
        let request = #"{"type":"control_request","request_id":"req-q","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","tool_use_id":"toolu_q","requires_user_interaction":true,"input":{"questions":[{"question":"Which color?","header":"Color","multiSelect":false,"options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Cool"}]}]}}}"#
        Self.ingest(session.receive(line: request, at: Self.start), into: &projector)
        let interaction = try #require(projector.pendingInteractions.first)
        #expect(interaction.kind == .question)
        #expect(interaction.prompt == "Which color?")
        // The session's status reads this: a question waits, and after the
        // answer nothing waits.
        #expect(session.waitingRequest == .init(requestID: "req-q", permissionSummary: nil))
        let answers = [RemoteInteractionAnswer(questionID: "q0", selectedOptionIDs: ["q0:o1"])]
        guard case .submitted(let line, let observations) = session.answer(responseID: "req-q", answers: answers, at: Self.start) else {
            Issue.record("Expected the answer to be submitted")
            return
        }
        let body = try #require((try Self.object(line)["response"] as? [String: Any])?["response"] as? [String: Any])
        let input = try #require(body["updatedInput"] as? [String: Any])
        #expect((input["answers"] as? [String: String]) == ["Which color?": "Blue"])
        #expect((input["questions"] as? [[String: Any]])?.count == 1)
        Self.ingest(observations, into: &projector)
        #expect(projector.pendingInteractions.isEmpty)
        #expect(session.waitingRequest == nil)

        // A permission request waits with what it asks for. The end of the
        // turn withdraws it.
        _ = session.receive(line: Self.permissionRequest(requestID: "req-p", callID: "toolu_p"), at: Self.start)
        #expect(session.waitingRequest?.requestID == "req-p")
        #expect(session.waitingRequest?.permissionSummary?.isEmpty == false)
        _ = session.receive(line: #"{"type":"result","subtype":"success","is_error":false}"#, at: Self.start)
        #expect(session.waitingRequest == nil)
    }

    @Test func oneRequestWaitsForEachToolCallAndAWithdrawnOneCloses() throws {
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        Self.ingest(session.receive(line: Self.systemInit(), at: Self.start), into: &projector)
        // Claude asks twice for one tool call. One approval shows.
        Self.ingest(session.receive(line: Self.permissionRequest(requestID: "req-1", callID: "toolu_1"), at: Self.start), into: &projector)
        Self.ingest(session.receive(line: Self.permissionRequest(requestID: "req-2", callID: "toolu_1"), at: Self.start), into: &projector)
        #expect(projector.pendingInteractions.count == 1)
        #expect(projector.pendingInteractions.first?.responseID == "req-2")
        #expect(session.pendingResponseIDs == ["req-2"])
        let allow = [RemoteInteractionAnswer(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["allow"])]
        let replaced = session.answer(responseID: "req-1", answers: allow, at: Self.start)
        #expect(replaced == .notPending)

        // Claude withdraws the request. Nobody answered it, so its
        // resolution names no answer, and takes no answerer.
        let withdrawal = Self.transcript(
            session.receive(line: #"{"type":"control_cancel_request","request_id":"req-2"}"#, at: Self.start)
        ).map { $0.answered(by: .mac) }
        #expect(Self.resolutions(in: withdrawal).map(\.resolution) == [.superseded])
        #expect(Self.resolutions(in: withdrawal).allSatisfy { $0.answers == nil && $0.answeredBy == nil })
        Self.ingest(withdrawal, into: &projector)
        #expect(projector.pendingInteractions.isEmpty)
        let withdrawn = session.answer(responseID: "req-2", answers: allow, at: Self.start)
        #expect(withdrawn == .notPending)

        // A request that this host cannot serve gets an error, not silence.
        let outputs = session.receive(
            line: #"{"type":"control_request","request_id":"req-x","request":{"subtype":"mcp_message"}}"#,
            at: Self.start
        )
        guard case .write(let line)? = outputs.first else {
            Issue.record("Expected an error response, got \(outputs)")
            return
        }
        #expect((try Self.object(line)["response"] as? [String: Any])?["subtype"] as? String == "error")
    }

    @Test func aRequestThatNobodyCanReadOrAnswerIsDenied() throws {
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        func deniedWithoutAsking(_ request: String) throws -> Bool {
            let outputs = session.receive(line: request, at: Self.start)
            guard case .write(let line)? = outputs.first, outputs.count == 1 else { return false }
            let body = try #require((try Self.object(line)["response"] as? [String: Any])?["response"] as? [String: Any])
            return body["behavior"] as? String == "deny" && session.pendingResponseIDs.isEmpty
        }
        // A command too long to show in full: no terminal shows the rest,
        // so an Allow would approve text that nobody read.
        let longCommand = String(repeating: "a", count: ClaudePermissionHook.maximumPreviewBytes + 1)
        #expect(try deniedWithoutAsking(
            #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"t1","input":{"command":"\#(longCommand)"}}}"#
        ))
        // A question in a shape that the answer form cannot show.
        #expect(try deniedWithoutAsking(
            #"{"type":"control_request","request_id":"r2","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","tool_use_id":"t2","requires_user_interaction":true,"input":{"questions":[{"question":"Q?","header":"H","multiSelect":false,"options":[{"label":"Only one"}]}]}}}"#
        ))
        // A tool that needs a form of its own.
        #expect(try deniedWithoutAsking(
            #"{"type":"control_request","request_id":"r3","request":{"subtype":"can_use_tool","tool_name":"mcp__forms__collect","tool_use_id":"t3","requires_user_interaction":true,"input":{"fields":["name"]}}}"#
        ))
        // A plan needs the user, and Allow is the approval of the plan.
        let plan = session.receive(
            line: #"{"type":"control_request","request_id":"r4","request":{"subtype":"can_use_tool","tool_name":"ExitPlanMode","tool_use_id":"t4","requires_user_interaction":true,"input":{"plan":"1. Do it."}}}"#,
            at: Self.start
        )
        #expect(session.pendingResponseIDs == ["r4"])
        #expect(Self.transcript(plan).isEmpty)
    }

    @Test func aTurnThatEndsWithAnErrorThatNobodyAskedForFailed() throws {
        var session = Self.readySession()
        _ = try Self.send("Work", id: "msg-1", to: &session)
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        // Claude Code could not set the turn up. Nobody stopped it.
        let outputs = session.receive(line: Self.result(subtype: "error_during_execution", answering: []), at: Self.start)
        #expect(outputs.contains(.turnEnded(.init(
            clientRequestIDs: [], failed: true, interrupted: false,
            errorMessage: ClaudeStreamFailure.unknown.message, claudeFailure: .unknown
        ))))

        // A deny tells Claude to stop: that end is the user's, not a failure.
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.permissionRequest(requestID: "req-1", callID: "toolu_1"), at: Self.start)
        let deny = [RemoteInteractionAnswer(questionID: ClaudePermissionDecision.questionID, selectedOptionIDs: ["deny"])]
        _ = session.answer(responseID: "req-1", answers: deny, at: Self.start)
        let denied = session.receive(line: Self.result(subtype: "error_during_execution", answering: []), at: Self.start)
        #expect(denied.contains(.turnEnded(.init(
            clientRequestIDs: [], failed: false, interrupted: true, queuedTurnCount: 0
        ))))
    }

    @Test func aProjectionThatStartsLateGetsTheStateNow() throws {
        var session = ClaudeStreamSession(at: Self.start)
        let beforeTheStart = session.currentStateObservations(at: Self.start)
        #expect(beforeTheStart.isEmpty)
        session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.permissionRequest(requestID: "req-1", callID: "toolu_1"), at: Self.start)

        // The projection was built again while a request waits.
        var projector = Self.projector()
        Self.ingest(session.currentStateObservations(at: Self.start), into: &projector)
        #expect(projector.pendingInteractions.first?.responseID == "req-1")
        #expect(projector.state == .awaitingInput)
    }

    // MARK: - Fixture

    static let start = Date(timeIntervalSince1970: 1_795_000_000)
    static let stamp = "2026-11-20T10:00:00.000Z"
    static let account = ClaudeStreamSession.Account(
        subscriptionType: "Claude Max",
        apiProvider: "firstParty",
        claudeCodeVersion: "2.1.332",
        permissionMode: "default"
    )

    static func readySession() -> ClaudeStreamSession {
        var session = ClaudeStreamSession(identity: "test", at: start)
        _ = session.startRequestLine()
        let outputs = session.receive(line: startAnswer(session), at: start)
        precondition(outputs.first == .ready(details: account.details))
        return session
    }

    static func projector() -> ConversationProjector {
        var projector = ConversationProjector(
            conversationID: RemoteConversationID(),
            provider: .claude,
            bindingID: UUID(),
            at: start.addingTimeInterval(-10)
        )
        projector.setHostReadsTurnState(true)
        return projector
    }

    static func ingest(_ outputs: [ClaudeStreamSession.Output], into projector: inout ConversationProjector) {
        ingest(outputs.flatMap { output -> [ProviderTranscriptObservation] in
            guard case .observations(let observations) = output else { return [] }
            return observations
        }, into: &projector)
    }

    static func ingest(_ observations: [ProviderTranscriptObservation], into projector: inout ConversationProjector) {
        for observation in observations {
            projector.ingest(observation)
        }
    }

    static func resolutions(in observations: [ProviderTranscriptObservation]) -> [ConversationInteractionResolvedPayload] {
        observations.compactMap { observation in
            guard case .transcript(.interactionResolved(let payload)) = observation.payload else { return nil }
            return payload
        }
    }

    static func transcript(_ outputs: [ClaudeStreamSession.Output]) -> [ProviderTranscriptObservation] {
        outputs.flatMap { output -> [ProviderTranscriptObservation] in
            guard case .observations(let observations) = output else { return [] }
            return observations.filter {
                if case .transcript = $0.payload { return true }
                return false
            }
        }
    }

    static func turnEndCount(in projector: ConversationProjector) -> Int {
        projector.events.filter { event in
            guard case .statusChanged(let payload) = event.payload,
                  case .openPrompt = payload.inputAvailability else { return false }
            return true
        }.count
    }

    /// The line of one message of the host.
    static func send(_ text: String, id: String, to session: inout ClaudeStreamSession) throws -> String {
        let line = session.messageLine(text: text, clientRequestID: id)
        return try #require(line)
    }

    static func object(_ line: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    static func messageID(of line: String) throws -> String {
        try #require(object(line)["uuid"] as? String)
    }

    static func startAnswer(
        _ session: ClaudeStreamSession,
        account: String = #"{"subscriptionType":"Claude Max","apiProvider":"firstParty"}"#,
        commands: [String] = []
    ) -> String {
        let commandList = commands.map { #"{"name":"\#($0)","description":""}"# }.joined(separator: ",")
        return #"{"type":"control_response","response":{"subtype":"success","request_id":"toastty-start-test","response":{"account":\#(account),"claude_code_version":"2.1.332","current_permission_mode":"default","commands":[\#(commandList)]}}}"#
            .replacingOccurrences(of: "toastty-start-test", with: startRequestID(session))
    }

    /// The ID of the start request that `session` wrote.
    static func startRequestID(_ session: ClaudeStreamSession) -> String {
        var copy = session
        let line = copy.startRequestLine()
        return (try? object(line))?["request_id"] as? String ?? ""
    }

    static func systemInit(apiKeySource: String = "none") -> String {
        #"{"type":"system","subtype":"init","session_id":"native-1","model":"claude-haiku","permissionMode":"default","apiKeySource":"\#(apiKeySource)"}"#
    }

    static func user(
        _ text: String,
        uuid: String,
        replay: Bool = false,
        synthetic: Bool = false,
        timestamp: String = stamp
    ) -> String {
        #"{"type":"user","uuid":"\#(uuid)","session_id":"native-1","parent_tool_use_id":null,"timestamp":"\#(timestamp)","isReplay":\#(replay),"isSynthetic":\#(synthetic),"message":{"role":"user","content":"\#(text)"}}"#
    }

    static func assistantText(_ text: String, uuid: String, messageID: String) -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","session_id":"native-1","parent_tool_use_id":null,"timestamp":"\#(stamp)","message":{"id":"\#(messageID)","model":"claude-haiku","stop_reason":null,"content":[{"type":"text","text":"\#(text)"}]}}"#
    }

    static func assistantToolUse(callID: String, uuid: String, messageID: String) -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","session_id":"native-1","parent_tool_use_id":null,"timestamp":"\#(stamp)","message":{"id":"\#(messageID)","model":"claude-haiku","stop_reason":null,"content":[{"type":"tool_use","id":"\#(callID)","name":"Bash","input":{"command":"ls"}}]}}"#
    }

    static func toolResult(callID: String, uuid: String) -> String {
        #"{"type":"user","uuid":"\#(uuid)","session_id":"native-1","parent_tool_use_id":null,"timestamp":"\#(stamp)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(callID)","content":"ok"}]}}"#
    }

    static func result(subtype: String = "success", answering messageIDs: [String]) -> String {
        let ids = messageIDs.map { #""\#($0)""# }.joined(separator: ",")
        return #"{"type":"result","subtype":"\#(subtype)","is_error":\#(subtype != "success"),"stop_reason":"end_turn","user_message_uuids":[\#(ids)],"queued_turn_count":0}"#
    }

    static func turnEnds(_ outputs: [ClaudeStreamSession.Output]) -> [DirectSessionTurnEnd] {
        outputs.compactMap { output in
            guard case .turnEnded(let end) = output else { return nil }
            return end
        }
    }

    static func providerError(
        _ error: String, _ text: String, answering id: String,
        status: Int? = nil, uuid: String = "failure", parentToolUseID: String? = nil
    ) -> String {
        ClaudeStreamSession.jsonLine([
            "type": "assistant", "session_id": "native-1", "timestamp": stamp, "uuid": uuid,
            "error": error, "is_api_error_message": true, "user_message_uuid": id,
            "api_error_status": status.map { $0 as Any } ?? NSNull(),
            "parent_tool_use_id": parentToolUseID.map { $0 as Any } ?? NSNull(),
            "message": ["model": "<synthetic>", "stop_reason": "stop_sequence",
                        "content": [["type": "text", "text": text]]],
        ])
    }

    static func failedResult(answering id: String? = nil, status: Int? = nil) -> String {
        ClaudeStreamSession.jsonLine([
            "type": "result", "subtype": "success", "is_error": true, "stop_reason": "stop_sequence",
            "terminal_reason": "api_error", "session_id": "native-1",
            "user_message_uuid": id.map { $0 as Any } ?? NSNull(),
            "api_error_status": status.map { $0 as Any } ?? NSNull(),
        ])
    }

    static func permissionRequest(requestID: String, callID: String) -> String {
        #"{"type":"control_request","request_id":"\#(requestID)","request":{"subtype":"can_use_tool","tool_name":"Bash","display_name":"Bash","tool_use_id":"\#(callID)","decision_reason":"This command requires approval","input":{"command":"git push origin main","timeout":120000},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"git push origin main"}],"behavior":"allow","destination":"localSettings"}]}}"#
    }
}

struct ClaudeStreamLaunchTests {
    @Test func theStreamArgumentsFollowTheClaudeCommandOfThePlan() throws {
        let launch = try ClaudeStreamLaunch.make(
            plannedArguments: ["claude", "--settings", "/tmp/s.json", "--plugin-dir", "/tmp/p", "--model", "opus"],
            resumeNativeSessionID: nil,
            baseEnvironment: ["HOME": "/Users/me", "PATH": "/usr/bin"],
            terminalEnvironment: ["PATH": "/shims:/opt/bin", "TOASTTY_SOCKET_PATH": "/tmp/t.sock"],
            plannedEnvironment: ["TOASTTY_SESSION_ID": "s1"],
            directory: "/tmp/coordinator"
        )
        #expect(launch.executablePath == "/usr/bin/env")
        #expect(launch.arguments == ["claude"] + ClaudeStreamLaunch.streamArguments
            + ["--settings", "/tmp/s.json", "--plugin-dir", "/tmp/p", "--model", "opus"])
        #expect(launch.directory == "/tmp/coordinator")
        // The terminal's PATH and the plan's values win over the app's.
        #expect(launch.environment["PATH"] == "/shims:/opt/bin")
        #expect(launch.environment["TOASTTY_SESSION_ID"] == "s1")
        #expect(launch.environment["HOME"] == "/Users/me")
        // The command is found on PATH, past Toastty's own launcher.
        #expect(launch.environment[ToasttyLaunchContextEnvironment.managedAgentShimBypassKey] == "1")
    }

    @Test func aResumeNamesTheConversationAndAWrapperKeepsItsPlace() throws {
        let launch = try ClaudeStreamLaunch.make(
            plannedArguments: ["sv", "exec", "--", "claude", "--model", "opus"],
            resumeNativeSessionID: "native-1",
            baseEnvironment: [:],
            terminalEnvironment: [:],
            plannedEnvironment: [:],
            directory: "/tmp"
        )
        #expect(launch.arguments == ["sv", "exec", "--", "claude"] + ClaudeStreamLaunch.streamArguments
            + ["--resume", "native-1", "--model", "opus"])
    }

    @Test func aPlanThatAlreadyResumesIsNotGivenASecondResume() throws {
        let launch = try ClaudeStreamLaunch.make(
            plannedArguments: ["claude", "--resume", "native-1", "--model", "opus"],
            resumeNativeSessionID: "native-1",
            baseEnvironment: [:],
            terminalEnvironment: [:],
            plannedEnvironment: [:],
            directory: "/tmp"
        )
        #expect(launch.arguments == ["claude"] + ClaudeStreamLaunch.streamArguments
            + ["--resume", "native-1", "--model", "opus"])
        // A plan that names another conversation is refused.
        #expect(throws: ClaudeStreamLaunch.LaunchError.unsupportedArgument("--resume")) {
            try ClaudeStreamLaunch.make(
                plannedArguments: ["claude", "--resume", "native-2"],
                resumeNativeSessionID: "native-1",
                baseEnvironment: [:],
                terminalEnvironment: [:],
                plannedEnvironment: [:],
                directory: "/tmp"
            )
        }
    }

    @Test func aWrapperThatSetsAnAPIKeyForTheCommandIsRefused() {
        #expect(throws: ClaudeStreamLaunch.LaunchError.unsupportedArgument("ANTHROPIC_API_KEY=…")) {
            try ClaudeStreamLaunch.make(
                plannedArguments: ["env", "ANTHROPIC_API_KEY=k1", "claude"],
                resumeNativeSessionID: nil,
                baseEnvironment: [:],
                terminalEnvironment: [:],
                plannedEnvironment: [:],
                directory: "/tmp"
            )
        }
    }

    @Test func noAPIKeyAndNoOuterClaudeSessionReachTheProcess() throws {
        let launch = try ClaudeStreamLaunch.make(
            plannedArguments: ["claude"],
            resumeNativeSessionID: nil,
            baseEnvironment: ["ANTHROPIC_API_KEY": "k1", "CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "outer", "KEEP": "1"],
            terminalEnvironment: ["ANTHROPIC_AUTH_TOKEN": "k2"],
            plannedEnvironment: ["ANTHROPIC_API_KEY": "k3"],
            directory: "/tmp"
        )
        #expect(launch.environment["ANTHROPIC_API_KEY"] == nil)
        #expect(launch.environment["ANTHROPIC_AUTH_TOKEN"] == nil)
        #expect(launch.environment["CLAUDECODE"] == nil)
        #expect(launch.environment["CLAUDE_CODE_SESSION_ID"] == nil)
        #expect(launch.environment["KEEP"] == "1")
    }

    @Test(arguments: ["--bare", "--print", "--output-format=json", "--resume", "--session-id"])
    func aProfileArgumentThatTheSessionCannotKeepIsRefused(argument: String) {
        #expect(throws: ClaudeStreamLaunch.LaunchError.unsupportedArgument(
            argument.split(separator: "=").first.map(String.init) ?? argument
        )) {
            try ClaudeStreamLaunch.make(
                plannedArguments: ["claude", "--model", "opus", argument],
                resumeNativeSessionID: nil,
                baseEnvironment: [:],
                terminalEnvironment: [:],
                plannedEnvironment: [:],
                directory: "/tmp"
            )
        }
    }
}

struct AgentLineProcessTests {
    /// A stand-in for Claude Code: it answers each line with one line, so
    /// the test sees both directions, a line split over two writes, the
    /// error output and the exit.
    @Test func linesGoBothWaysAndTheExitComesLast() async throws {
        let script = """
        printf '{"type":"hel'; sleep 0.05; printf 'lo"}\\n'
        while IFS= read -r line; do printf 'got:%s\\n' "$line"; done
        echo 'bye' >&2
        exit 3
        """
        let events = Events()
        let process = AgentLineProcess(
            launch: AgentProcessLaunch(
                executablePath: "/bin/sh",
                arguments: ["-c", script],
                environment: ["PATH": "/usr/bin:/bin"],
                directory: NSTemporaryDirectory()
            )
        ) { events.append($0) }
        try process.start()
        #expect(process.processIdentifier != nil)
        #expect(process.write(line: #"{"type":"user"}"#))
        #expect(process.write(line: "second"))
        try await events.wait { $0.count >= 3 }
        process.terminate(gracePeriod: 5)
        try await events.wait { $0.last?.isExit == true }
        #expect(events.all == [
            .line(#"{"type":"hello"}"#),
            .line(#"got:{"type":"user"}"#),
            .line("got:second"),
            .exited(status: 3, errorOutput: "bye\n"),
        ])
        #expect(process.write(line: "late") == false)
        #expect(process.processIdentifier == nil)
    }

    /// A descendant that keeps the output pipes open does not hold the exit
    /// back, and nothing comes after the exit.
    @Test func theExitComesWhenADescendantKeepsTheOutputOpen() async throws {
        let events = Events()
        let process = AgentLineProcess(
            launch: AgentProcessLaunch(
                executablePath: "/bin/sh",
                // The descendant keeps only standard input, output and
                // error: on Linux, Foundation learns of the exit through
                // another inherited descriptor, which would hold it back.
                arguments: ["-c", #"""
                (for fd in $(ls /dev/fd); do [ "$fd" -gt 2 ] && eval "exec $fd>&-"; done 2>/dev/null; exec sleep 30) &
                echo "descendant:$!"
                exit 4
                """#],
                environment: ["PATH": "/usr/bin:/bin"],
                directory: NSTemporaryDirectory()
            )
        ) { events.append($0) }
        let started = ContinuousClock.now
        try process.start()
        try await events.wait { $0.last?.isExit == true }
        let elapsed = ContinuousClock.now - started
        try await Task.sleep(for: .milliseconds(300))
        let all = events.all
        if case let .line(text)? = all.first, let descendant = Int32(text.dropFirst("descendant:".count)) {
            _ = kill(descendant, SIGKILL)
        }
        #expect(elapsed < .seconds(5))
        #expect(all.count == 2)
        #expect(all.last == .exited(status: 4, errorOutput: ""))
    }

    // MARK: - The app ends without ending the process

    /// The second process ignores SIGTERM, as a busy one can for a while.
    @Test(arguments: [("exec sleep 60", SIGTERM), ("trap '' TERM; exec sleep 60", SIGKILL)])
    func theGuardEndsAProcessThatTheAppLeftBehind(script: String, signal: Int32) async throws {
        let child = try Self.child(script)
        defer { if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) } }
        let orphanGuard = try ChildProcessOrphanGuard(childProcessIdentifier: child.processIdentifier)
        // The shell needs a moment to set its trap.
        try await Task.sleep(for: .milliseconds(300))
        #expect(child.isRunning)

        orphanGuard.closeAsAtTheAppsEnd()

        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while child.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(child.isRunning == false)
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(child.terminationStatus == signal)
    }

    @Test func aReleasedGuardSignalsNothing() async throws {
        let child = try Self.child("exec sleep 60")
        defer { if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) } }
        let orphanGuard = try ChildProcessOrphanGuard(childProcessIdentifier: child.processIdentifier)

        orphanGuard.release()
        // A second close, as when the guard's owner goes away, adds nothing.
        orphanGuard.closeAsAtTheAppsEnd()

        try await Task.sleep(for: .seconds(1))
        #expect(child.isRunning)
    }

    private static func child(_ script: String) throws -> Process {
        let child = Process()
        #if os(Linux)
        // A child launched from the test runner can inherit a blocked
        // SIGTERM. Start with the default mask and disposition for TERM,
        // then let the shell script choose whether to ignore it.
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", """
        import os, signal, sys
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        os.execv("/bin/sh", ["/bin/sh", "-c", sys.argv[1]])
        """, script]
        #else
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", script]
        #endif
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        return child
    }

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [AgentLineProcess.Event] = []

        var all: [AgentLineProcess.Event] { lock.withLock { events } }

        func append(_ event: AgentLineProcess.Event) {
            lock.withLock { events.append(event) }
        }

        func wait(_ condition: ([AgentLineProcess.Event]) -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while condition(all) == false {
                guard ContinuousClock.now < deadline else {
                    Issue.record("Timed out; events: \(all)")
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
}

private extension AgentLineProcess.Event {
    var isExit: Bool {
        if case .exited = self { return true }
        return false
    }
}
